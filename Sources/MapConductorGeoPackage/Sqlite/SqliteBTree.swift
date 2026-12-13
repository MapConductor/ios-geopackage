import Foundation

/**
 Walks SQLite's B-trees: table trees keyed by rowid, index trees keyed by
 record. https://www.sqlite.org/fileformat2.html#b_tree_pages

 js-sdk-core's `SqliteBTree.ts` and android-geopackage's `SqliteBTree.kt` are
 the same code.
 */
final class SqliteBTree: @unchecked Sendable {
    /// A table row as stored: its rowid and its record, overflow included.
    struct StoredRow {
        let rowid: Int64
        let payload: [UInt8]
    }

    private struct Page {
        let number: Int64
        let type: UInt8
        let bytes: [UInt8]
        let cellOffsets: [Int]
        /// The right-most child of an interior page; 0 on a leaf.
        let rightChild: Int64

        var interior: Bool { type == SqliteBTree.interiorIndex || type == SqliteBTree.interiorTable }

        func childAt(_ cell: Int) -> Int64 { bytes.u32(cellOffsets[cell]) }
    }

    private static let interiorIndex: UInt8 = 2
    private static let interiorTable: UInt8 = 5
    private static let leafIndex: UInt8 = 10
    private static let leafTable: UInt8 = 13

    /// Deeper than any real tree; a cycle in a damaged file stops here instead of looping.
    private static let maxDepth = 40

    private let pager: SqlitePager

    init(pager: SqlitePager) {
        self.pager = pager
    }

    private func readPage(_ number: Int64, table: Bool) throws -> Page {
        let bytes = try pager.page(number)
        let start = number == 1 ? 100 : 0
        let type = bytes[start]
        let ok = table
            ? type == Self.interiorTable || type == Self.leafTable
            : type == Self.interiorIndex || type == Self.leafIndex
        guard ok else {
            throw SqliteFormatError("page \(number) is not a \(table ? "table" : "index") b-tree page (type \(type))")
        }
        let interior = type == Self.interiorIndex || type == Self.interiorTable
        let cellCount = bytes.u16(start + 3)
        let pointers = start + (interior ? 12 : 8)
        let offsets = (0 ..< cellCount).map { bytes.u16(pointers + $0 * 2) }
        return Page(
            number: number,
            type: type,
            bytes: bytes,
            cellOffsets: offsets,
            rightChild: interior ? bytes.u32(start + 8) : 0
        )
    }

    /// The payload of a cell that starts at `offset` (after its child pointer), overflow pages followed.
    private func payload(_ page: Page, _ offset: Int, tableLeaf: Bool) throws -> [UInt8] {
        let (sizeValue, sizeLength) = try readVarint(page.bytes, offset)
        let size = Int(sizeValue)
        var at = offset + sizeLength
        if tableLeaf { at += try readVarint(page.bytes, at).1 }
        let usable = pager.header.usableSize
        let maxLocal = tableLeaf ? usable - 35 : ((usable - 12) * 64 / 255) - 23
        if size <= maxLocal { return Array(page.bytes[at ..< at + size]) }

        let minLocal = ((usable - 12) * 32 / 255) - 23
        let k = minLocal + ((size - minLocal) % (usable - 4))
        let local = k <= maxLocal ? k : minLocal
        var out = [UInt8]()
        out.reserveCapacity(size)
        out.append(contentsOf: page.bytes[at ..< at + local])
        var next = page.bytes.u32(at + local)
        var hops = 0
        while out.count < size {
            hops += 1
            guard next != 0, hops <= 1_000_000 else {
                throw SqliteFormatError("overflow chain of page \(page.number) is broken")
            }
            let overflow = try pager.page(next)
            let take = min(usable - 4, size - out.count)
            out.append(contentsOf: overflow[4 ..< 4 + take])
            next = overflow.u32(0)
        }
        return out
    }

    /// The row whose rowid is `rowid` in the table rooted at `root`, or nil.
    func findRow(root: Int64, rowid: Int64) throws -> StoredRow? {
        var number = root
        for _ in 0 ..< Self.maxDepth {
            let page = try readPage(number, table: true)
            if page.type == Self.leafTable {
                var low = 0
                var high = page.cellOffsets.count - 1
                while low <= high {
                    let middle = (low + high) / 2
                    let offset = page.cellOffsets[middle]
                    let sizeLength = try readVarint(page.bytes, offset).1
                    let key = try readVarint(page.bytes, offset + sizeLength).0
                    if key == rowid { return StoredRow(rowid: rowid, payload: try payload(page, offset, tableLeaf: true)) }
                    if key < rowid { low = middle + 1 } else { high = middle - 1 }
                }
                return nil
            }
            // An interior cell's left child holds the rowids up to its key.
            var low = 0
            var high = page.cellOffsets.count
            while low < high {
                let middle = (low + high) / 2
                let key = try readVarint(page.bytes, page.cellOffsets[middle] + 4).0
                if key < rowid { low = middle + 1 } else { high = middle }
            }
            number = low < page.cellOffsets.count ? page.childAt(low) : page.rightChild
        }
        throw SqliteFormatError("table b-tree at page \(root) is deeper than \(Self.maxDepth)")
    }

    /**
     Every row of the table rooted at `root`, in rowid order, handed to
     `visit` one at a time; `visit` returns false to stop.
     */
    func scanTable(root: Int64, _ visit: (StoredRow) throws -> Bool) throws {
        _ = try scan(root, depth: 0, visit)
    }

    private func scan(_ number: Int64, depth: Int, _ visit: (StoredRow) throws -> Bool) throws -> Bool {
        guard depth <= Self.maxDepth else { throw SqliteFormatError("table b-tree is deeper than \(Self.maxDepth)") }
        let page = try readPage(number, table: true)
        if page.type == Self.leafTable {
            for offset in page.cellOffsets {
                let sizeLength = try readVarint(page.bytes, offset).1
                let rowid = try readVarint(page.bytes, offset + sizeLength).0
                if try !visit(StoredRow(rowid: rowid, payload: try payload(page, offset, tableLeaf: true))) {
                    return false
                }
            }
            return true
        }
        for cell in page.cellOffsets.indices {
            if try !scan(page.childAt(cell), depth: depth + 1, visit) { return false }
        }
        return try scan(page.rightChild, depth: depth + 1, visit)
    }

    /**
     The index entries whose first `key.count` columns equal `key`, in index
     order. Each entry is the indexed columns followed by the rowid.

     - Parameter descending: per key column, whether the index sorts it DESC
     */
    func findInIndex(
        root: Int64,
        key: [SqliteValue],
        descending: [Bool],
        encoding: SqliteTextEncoding
    ) throws -> [[SqliteValue]] {
        var found: [[SqliteValue]] = []

        func compare(_ entry: [SqliteValue]) -> Int {
            for i in key.indices {
                let c = compareValues(i < entry.count ? entry[i] : .null, key[i])
                if c != 0 { return descending[i] ? -c : c }
            }
            return 0
        }

        func visit(_ number: Int64, _ depth: Int) throws {
            guard depth <= Self.maxDepth else {
                throw SqliteFormatError("index b-tree at page \(root) is deeper than \(Self.maxDepth)")
            }
            let page = try readPage(number, table: false)
            let skip = page.interior ? 4 : 0
            func entryAt(_ cell: Int) throws -> [SqliteValue] {
                try decodeRecord(try payload(page, page.cellOffsets[cell] + skip, tableLeaf: false), encoding)
            }

            // The first cell that is not below the key.
            var low = 0
            var high = page.cellOffsets.count
            while low < high {
                let middle = (low + high) / 2
                if compare(try entryAt(middle)) < 0 { low = middle + 1 } else { high = middle }
            }
            for cell in low ..< page.cellOffsets.count {
                let entry = try entryAt(cell)
                let c = compare(entry)
                // Everything in a cell's left child sorts at or before the cell.
                if page.interior { try visit(page.childAt(cell), depth + 1) }
                if c > 0 { return }
                found.append(entry)
            }
            if page.interior { try visit(page.rightChild, depth + 1) }
        }

        try visit(root, 0)
        return found
    }
}
