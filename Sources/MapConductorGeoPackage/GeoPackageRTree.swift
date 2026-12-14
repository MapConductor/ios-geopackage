import Foundation

/**
 A feature table's spatial index (the `gpkg_rtree_index` extension), read
 from the shadow table SQLite keeps it in.

 An R-tree is a SQLite virtual table, so its rows are not in a B-tree of its
 own: they are nodes in `rtree_<table>_<column>_node`, one blob per node, by
 node number, with the root at 1. A node is a big-endian depth (meaningful on
 the root only), a cell count, and cells of a 64-bit id and the box as four
 32-bit floats -- min x, max x, min y, max y. In a leaf the id is the
 feature's rowid; above, it is a child node's number.
 https://sqlite.org/src/file/ext/rtree/rtree.c

 The floats are rounded outwards when written, so a box found here may be a
 little larger than the feature's own: a search can only find too much, never
 too little.

 js-sdk-core's `GeoPackageRTree` and android-geopackage's are the same class.
 */
public final class GeoPackageRTree: @unchecked Sendable {
    private let database: SqliteDatabase
    private let nodeTable: String
    /// Levels below the root; 0 when the root is a leaf.
    public let depth: Int
    /// Cells in the root.
    public let rootCells: Int
    /// Most cells a node can hold, from the node size.
    public let capacity: Int

    /// A cell: the 64-bit id and four 32-bit floats.
    private static let cellBytes = 8 + 4 * 4

    private init(database: SqliteDatabase, nodeTable: String, depth: Int, rootCells: Int, capacity: Int) {
        self.database = database
        self.nodeTable = nodeTable
        self.depth = depth
        self.rootCells = rootCells
        self.capacity = capacity
    }

    /// The index of `column` in `table`, or nil when the file has none.
    public static func open(database: SqliteDatabase, table: String, column: String) throws -> GeoPackageRTree? {
        let nodeTable = "rtree_\(table)_\(column)_node"
        guard database.table(nodeTable) != nil else { return nil }
        guard let data = try database.row(nodeTable, rowid: 1)?["data"].data, data.count >= 4 else { return nil }
        let bytes = [UInt8](data)
        return GeoPackageRTree(
            database: database,
            nodeTable: nodeTable,
            depth: bytes.u16(0),
            rootCells: bytes.u16(2),
            capacity: (bytes.count - 4) / cellBytes
        )
    }

    /**
     About how many features the index holds, from the root alone: a guess
     good to an order of magnitude, for choosing zoom levels without reading
     the tree.
     */
    public func estimateCount() -> Double {
        // Nodes run about two thirds full.
        Double(rootCells) * pow(max(2, Double(capacity) * 0.67), Double(depth))
    }

    /**
     The rowids of the features whose boxes meet `box`, in no particular
     order. The nodes of a level are read together, so a search costs about
     one round of reads per level.

     - Throws: when a node cannot be read now
     */
    public func search(_ box: GeoPackageEnvelope) throws -> [Int64] {
        var level: [Int64] = [1]
        for d in stride(from: depth, through: 0, by: -1) {
            var next: [Int64] = []
            let nodes = try GeoPackageReads.all(level) { [database, nodeTable] node in
                try database.row(nodeTable, rowid: node)
            }
            for node in nodes {
                guard let data = node?["data"].data, data.count >= 4 else {
                    throw GeoPackageError("\(nodeTable) is missing a node")
                }
                let bytes = [UInt8](data)
                let cells = bytes.u16(2)
                for i in 0 ..< cells {
                    let at = 4 + i * Self.cellBytes
                    if at + Self.cellBytes > bytes.count { break }
                    let minX = Double(bytes.f32(at + 8))
                    let maxX = Double(bytes.f32(at + 12))
                    let minY = Double(bytes.f32(at + 16))
                    let maxY = Double(bytes.f32(at + 20))
                    if maxX < box.minX || minX > box.maxX || maxY < box.minY || minY > box.maxY { continue }
                    next.append(bytes.i64(at))
                }
            }
            if d == 0 { return next }
            level = next
            if level.isEmpty { return [] }
        }
        return []
    }
}

extension Array where Element == UInt8 {
    /// A big-endian 32-bit float.
    @inline(__always) func f32(_ at: Int) -> Float {
        Float(bitPattern: UInt32(truncatingIfNeeded: u32(at)))
    }

    /// A big-endian 64-bit integer.
    @inline(__always) func i64(_ at: Int) -> Int64 {
        var value: UInt64 = 0
        for i in 0 ..< 8 { value = value << 8 | UInt64(self[at + i]) }
        return Int64(bitPattern: value)
    }
}

/**
 Reads that are independent of each other, run together.

 A remote file answers a read in a round trip, and the rows a tile needs, or
 the nodes of one level of an R-tree, do not depend on each other: asking for
 them one after another would cost a round trip each. The pager reads a block
 that two of them share once.
 */
enum GeoPackageReads {
    /// Reads in flight at once, per call.
    private static let width = 16

    /// `read` of every item, in order. The first failure is thrown once every read has finished or failed.
    static func all<T, R>(_ items: [T], _ read: @escaping (T) throws -> R) throws -> [R] {
        if items.count <= 1 { return try items.map(read) }
        let lock = NSLock()
        var results = [R?](repeating: nil, count: items.count)
        var failure: Error?
        let chunks = min(width, items.count)
        DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
            var i = chunk
            while i < items.count {
                do {
                    let value = try read(items[i])
                    lock.lock()
                    results[i] = value
                    lock.unlock()
                } catch {
                    lock.lock()
                    if failure == nil { failure = error }
                    lock.unlock()
                }
                i += chunks
            }
        }
        if let failure { throw failure }
        return results.map { $0! }
    }
}
