import Foundation
import MapConductorPMTiles

/// What the 100-byte header at the start of the file says.
public struct SqliteFileHeader: Equatable, Sendable {
    public let pageSize: Int
    /// The page size less the bytes each page reserves at its end for extensions.
    public let usableSize: Int
    /// Pages in the file, or nil when the header's count is stale and cannot be trusted.
    public let pageCount: Int64?
    public let textEncoding: SqliteTextEncoding
    /// The file was last written in WAL mode; changes not yet checkpointed are not in it.
    public let wal: Bool
    /// Goes up whenever the file is written outside WAL mode: a cheap way to
    /// tell one version of a file from the next, for cache keys.
    public let changeCounter: Int64
}

private let magic = Array("SQLite format 3\u{0}".utf8)

func parseSqliteHeader(_ bytes: [UInt8]) throws -> SqliteFileHeader {
    guard bytes.count >= 100 else {
        throw SqliteFormatError("not a SQLite database: the file is shorter than its header")
    }
    guard Array(bytes[0 ..< magic.count]) == magic else { throw SqliteFormatError("not a SQLite database") }
    let rawPageSize = bytes.u16(16)
    let pageSize = rawPageSize == 1 ? 65536 : rawPageSize
    guard pageSize >= 512, pageSize & (pageSize - 1) == 0 else {
        throw SqliteFormatError("not a SQLite database: page size \(pageSize)")
    }
    let readVersion = Int(bytes[19])
    guard readVersion <= 2 else {
        throw SqliteFormatError("SQLite file format read version \(readVersion) is newer than this reader")
    }
    let reserved = Int(bytes[20])
    let textEncoding: SqliteTextEncoding
    switch bytes.u32(56) {
    case 2: textEncoding = .utf16le
    case 3: textEncoding = .utf16be
    default: textEncoding = .utf8
    }
    // The page count is valid only when written by a SQLite that also
    // updated the "version valid for" number to match the change counter.
    let pages = bytes.u32(28)
    let pageCount: Int64? = bytes.u32(24) == bytes.u32(92) && pages > 0 ? pages : nil
    return SqliteFileHeader(
        pageSize: pageSize,
        usableSize: pageSize - reserved,
        pageCount: pageCount,
        textEncoding: textEncoding,
        wal: readVersion == 2,
        changeCounter: bytes.u32(24)
    )
}

/**
 Pages of the file, read in blocks of several pages at a time and kept.

 A remote database costs a round trip per read, and the pages a lookup walks
 -- an index, then the table, then the blob's overflow chain -- are often
 near each other, so one 64 KiB read usually serves several of them.

 Safe to use from several threads: a block two callers want is read once.
 */
final class SqlitePager: @unchecked Sendable {
    let header: SqliteFileHeader
    private let source: PMTilesByteSource
    private let blockSize: Int
    private let maxBlocks: Int

    /// A block being read, or read: waiters block on `done` until `bytes` or `error` is set.
    private final class Block {
        let done = DispatchSemaphore(value: 0)
        var bytes: [UInt8]?
        var error: Error?
    }

    private let lock = NSLock()
    private var blocks: [Int64: Block] = [:]
    /// Block numbers, least recently used first.
    private var order: [Int64] = []

    init(source: PMTilesByteSource, header: SqliteFileHeader, readAheadBytes: Int, cacheBytes: Int, firstBlock: [UInt8]?) {
        self.source = source
        self.header = header
        blockSize = max(header.pageSize, (readAheadBytes + header.pageSize - 1) / header.pageSize * header.pageSize)
        maxBlocks = max(4, cacheBytes / blockSize)
        if let firstBlock, firstBlock.count >= min(blockSize, header.pageSize) {
            let block = Block()
            block.bytes = Array(firstBlock.prefix(blockSize))
            blocks[0] = block
            order = [0]
        }
    }

    /// Page `number`, counting from 1, whole: page 1 includes the file header.
    func page(_ number: Int64) throws -> [UInt8] {
        if number < 1 || (header.pageCount.map { number > $0 } ?? false) {
            throw SqliteFormatError("page \(number) is not in the database")
        }
        let offset = (number - 1) * Int64(header.pageSize)
        let index = offset / Int64(blockSize)
        let block = try self.block(index)
        let start = Int(offset - index * Int64(blockSize))
        guard block.count >= start + header.pageSize else {
            throw SqliteFormatError("page \(number) is past the end of the file")
        }
        return Array(block[start ..< start + header.pageSize])
    }

    /// Drops every page read so far.
    func clear() {
        lock.lock()
        blocks.removeAll()
        order.removeAll()
        lock.unlock()
    }

    private func block(_ index: Int64) throws -> [UInt8] {
        lock.lock()
        let block: Block
        var mine = false
        if let existing = blocks[index] {
            block = existing
            if let position = order.firstIndex(of: index) { order.remove(at: position) }
            order.append(index)
        } else {
            block = Block()
            blocks[index] = block
            order.append(index)
            mine = true
            while order.count > maxBlocks {
                blocks.removeValue(forKey: order.removeFirst())
            }
        }
        let ready = block.bytes
        lock.unlock()
        if let ready { return ready }

        if mine {
            do {
                let bytes = Array(try source.read(offset: index * Int64(blockSize), length: blockSize))
                lock.lock()
                block.bytes = bytes
                lock.unlock()
            } catch {
                // A read that failed is forgotten, so the next request tries again.
                lock.lock()
                block.error = error
                if blocks[index] === block {
                    blocks.removeValue(forKey: index)
                    order.removeAll { $0 == index }
                }
                lock.unlock()
            }
            // Wake every waiter: each takes the signal and passes it on.
            block.done.signal()
        } else {
            block.done.wait()
            block.done.signal()
        }
        lock.lock()
        defer { lock.unlock() }
        if let error = block.error { throw error }
        return block.bytes ?? []
    }
}
