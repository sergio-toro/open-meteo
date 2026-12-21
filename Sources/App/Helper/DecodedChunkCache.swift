import Foundation
import Synchronization

/// Process-wide cache of fully decoded local 3D time-series chunks, keyed by `(inode, mtimeNs, segmentStart)`.
/// Sharded across 256 independent mutexes with FIFO eviction to eliminate lock contention across concurrent requests.
/// Invalidated automatically when `sync` replaces a `.om` file atomically (new inode and/or mtime).
final class GlobalDecodedChunkCache: Sendable {
    static let shardCount = 256
    private static let shardMask: UInt64 = UInt64(shardCount - 1)

    static let shared = GlobalDecodedChunkCache(maxBytes: defaultMaxBytes())

    private static func defaultMaxBytes() -> Int {
        if let env = ProcessInfo.processInfo.environment["DECODED_CHUNK_CACHE_MB"],
           let mb = Int(env) {
            return max(0, mb) * 1024 * 1024
        }
        let subcommand = ProcessInfo.processInfo.arguments.dropFirst().first
        if subcommand == nil || subcommand == "serve" {
            return 1536 * 1024 * 1024
        }
        return 0
    }

    struct Key: Hashable, Sendable {
        let inode: UInt64
        let mtimeNs: Int64
        let segmentStart: Int

        static func shardHash(inode: UInt64, mtimeNs: Int64, segmentStart: Int) -> UInt64 {
            var h = inode &* 0x9e3779b97f4a7c15
            h ^= UInt64(bitPattern: mtimeNs) &* 0xbf58476d1ce4e5b9
            h ^= UInt64(bitPattern: Int64(segmentStart)) &* 0x94d049bb133111eb
            h ^= h >> 30
            h = h &* 0xbf58476d1ce4e5b9
            h ^= h >> 27
            h = h &* 0x94d049bb133111eb
            h ^= h >> 31
            return h
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(Self.shardHash(inode: inode, mtimeNs: mtimeNs, segmentStart: segmentStart))
        }
    }

    struct Entry: Sendable {
        let data: [Float]
        let fileNTime: Int
        let cellCount: Int
    }

    private struct ShardState {
        var entries = [Key: Entry]()
        var order = [Key]()
        var oldest = 0
        var bytes = 0
    }

    private final class Shard: Sendable {
        let state = Mutex(ShardState())
    }

    private let shards: [Shard]
    let maxBytes: Int
    let shardMaxBytes: Int
    let isEnabled: Bool

    init(maxBytes: Int) {
        self.maxBytes = max(0, maxBytes)
        self.isEnabled = self.maxBytes > 0
        self.shardMaxBytes = self.isEnabled ? max(1, (self.maxBytes + Self.shardCount - 1) / Self.shardCount) : 0
        self.shards = self.isEnabled ? (0..<Self.shardCount).map { _ in Shard() } : []
    }

    func get(_ key: Key) -> Entry? {
        guard isEnabled else { return nil }
        let idx = Int(Key.shardHash(inode: key.inode, mtimeNs: key.mtimeNs, segmentStart: key.segmentStart) & Self.shardMask)
        return shards[idx].state.withLock { $0.entries[key] }
    }

    func insert(_ key: Key, _ entry: Entry) {
        guard isEnabled else { return }
        let size = entry.data.count * MemoryLayout<Float>.stride
        guard size > 0, size <= shardMaxBytes else { return }
        let idx = Int(Key.shardHash(inode: key.inode, mtimeNs: key.mtimeNs, segmentStart: key.segmentStart) & Self.shardMask)
        let maxShard = shardMaxBytes
        shards[idx].state.withLock { state in
            guard state.entries[key] == nil else {
                return
            }
            state.entries[key] = entry
            state.order.append(key)
            state.bytes += size
            while state.bytes > maxShard, state.oldest < state.order.count {
                if let removed = state.entries.removeValue(forKey: state.order[state.oldest]) {
                    state.bytes -= removed.data.count * MemoryLayout<Float>.stride
                }
                state.oldest += 1
            }
            if state.oldest >= 256, state.oldest * 2 >= state.order.count {
                state.order.removeFirst(state.oldest)
                state.oldest = 0
            }
        }
    }

    /// Total decoded bytes held across all shards.
    var bytes: Int {
        guard isEnabled else { return 0 }
        var total = 0
        for shard in shards {
            total += shard.state.withLock { $0.bytes }
        }
        return total
    }
}

/// Decoded time series of neighbouring grid cells, shared by all locations of one API request.
///
/// Time series files compress `chunknLocations` neighbouring cells of one grid row into one chunk. Requests with
/// many nearby locations would otherwise decode the same chunk again for every location and variable.
/// Entries are removed in insertion order once `maxBytes` is exceeded.
///
/// Create one cache per request. Locations of a request are read sequentially.
/// It also keeps the series directory of each variable read by the request, see `series(_:)`.
final class DecodedChunkCache: @unchecked Sendable {
    struct Key: Hashable {
        let domain: DomainRegistry
        let variable: String
        let ensembleMember: Int
        let previousDay: Int
        let timeChunk: Int
        /// First grid cell of the decoded row segment
        let segmentStart: Int
        /// Time steps read from the file
        let fileTime: Range<Int>

        /// Looked up for every location and variable. Combine the integers into one value; equality compares every field.
        func hash(into hasher: inout Hasher) {
            hasher.combine(variable)
            hasher.combine(domain.caseIndex &+ (ensembleMember &+ previousDay &<< 8) &<< 8 &+ segmentStart &<< 24 &+ timeChunk &<< 48 &+ fileTime.lowerBound &* 31 &+ fileTime.upperBound &* 1021)
        }
    }

    /// Integer-only key for the per-request hot path (avoids hashing `String` variable names).
    struct SegmentKey: Hashable {
        let seriesId: Int
        let timeChunk: Int
        /// First grid cell of the decoded row segment
        let segmentStart: Int
        /// Time steps read from the file
        let fileTimeLower: Int
        let fileTimeUpper: Int

        func hash(into hasher: inout Hasher) {
            var h = UInt64(bitPattern: Int64(seriesId)) &* 0x9e3779b97f4a7c15
            h ^= UInt64(bitPattern: Int64(timeChunk &+ segmentStart &<< 16)) &* 0xbf58476d1ce4e5b9
            h ^= UInt64(bitPattern: Int64(fileTimeLower &+ fileTimeUpper &<< 32)) &* 0x94d049bb133111eb
            hasher.combine(h)
        }
    }

    private var entries = [Key: [Float]]()
    /// Keys in insertion order. Entries before `oldest` were already removed.
    private var order = [Key]()
    private var oldest = 0

    private var segmentEntries = [SegmentKey: [Float]]()
    private var segmentOrder = [SegmentKey]()
    private var segmentOldest = 0

    private var currentBytes = 0

    /// Upper bound for the decoded data kept in memory
    let maxBytes: Int

    init(maxBytes: Int = 64 * 1024 * 1024) {
        self.maxBytes = maxBytes
    }

    func get(_ key: Key) -> [Float]? {
        entries[key]
    }

    func insert(_ key: Key, _ data: [Float]) {
        guard entries[key] == nil else {
            return
        }
        let size = data.count * MemoryLayout<Float>.stride
        entries[key] = data
        order.append(key)
        currentBytes += size
        evictIfNeeded()
    }

    func getSegment(_ key: SegmentKey) -> [Float]? {
        segmentEntries[key]
    }

    func insertSegment(_ key: SegmentKey, _ data: [Float]) {
        guard segmentEntries[key] == nil else {
            return
        }
        let size = data.count * MemoryLayout<Float>.stride
        segmentEntries[key] = data
        segmentOrder.append(key)
        currentBytes += size
        evictIfNeeded()
    }

    private func evictIfNeeded() {
        while currentBytes > maxBytes {
            if segmentOldest < segmentOrder.count {
                if let removed = segmentEntries.removeValue(forKey: segmentOrder[segmentOldest]) {
                    currentBytes -= removed.count * MemoryLayout<Float>.stride
                }
                segmentOldest += 1
            } else if oldest < order.count {
                if let removed = entries.removeValue(forKey: order[oldest]) {
                    currentBytes -= removed.count * MemoryLayout<Float>.stride
                }
                oldest += 1
            } else {
                break
            }
        }
        if oldest >= 1024, oldest * 2 >= order.count {
            order.removeFirst(oldest)
            oldest = 0
        }
        if segmentOldest >= 1024, segmentOldest * 2 >= segmentOrder.count {
            segmentOrder.removeFirst(segmentOldest)
            segmentOldest = 0
        }
    }

    /// Number of bytes currently held
    var bytes: Int {
        currentBytes
    }

    /// File name and series directory of a variable, resolved once per request.
    /// Reference type avoids copying the struct and retaining its fields on every read.
    final class ResolvedSeries: @unchecked Sendable {
        /// Name of the series directory, `omFileName.file` of the variable
        let file: String
        /// Nil if no file stores this series
        let directory: OmFileSystemManager.SeriesDirectory?
        /// Unique per-request integer identifier assigned when stored in `DecodedChunkCache`.
        fileprivate(set) var seriesId: Int
        /// Local chunk readers already opened during this request, keyed by timeChunk.
        var chunkReaders = [Int: OmFileLocalRemoteOmReader]()
        /// Single-slot MRU cache of the last global chunk hit for this series (avoids shard locks across adjacent locations).
        var lastGlobalKey: GlobalDecodedChunkCache.Key?
        var lastGlobalEntry: GlobalDecodedChunkCache.Entry?

        init(file: String, directory: OmFileSystemManager.SeriesDirectory?) {
            self.file = file
            self.directory = directory
            self.seriesId = 0
        }
    }

    struct SeriesKey<Variable: Hashable>: Hashable {
        let domain: DomainRegistry
        let variable: Variable
        let ensembleMember: Int
        let previousDay: Int

        func hash(into hasher: inout Hasher) {
            hasher.combine(variable)
            hasher.combine(domain.caseIndex &+ ensembleMember &<< 16 &+ previousDay &<< 32)
        }
    }

    /// Resolved series of one variable type.
    private final class SeriesTable<Variable: Hashable>: @unchecked Sendable {
        var entries = [SeriesKey<Variable>: ResolvedSeries]()
    }

    /// One `SeriesTable` per variable type, so keys keep their static type and are not converted to strings
    private var seriesTables = [ObjectIdentifier: any AnyObject & Sendable]()
    private var nextSeriesId = 1

    func series<Variable: Hashable>(_ key: SeriesKey<Variable>) -> ResolvedSeries? {
        guard let table = seriesTables[ObjectIdentifier(Variable.self)] else {
            return nil
        }
        return unsafeDowncast(table, to: SeriesTable<Variable>.self).entries[key]
    }

    /// Keep the first resolved series of a key. Returns the stored one.
    func insert<Variable: Hashable>(_ key: SeriesKey<Variable>, _ series: ResolvedSeries) -> ResolvedSeries {
        let id = ObjectIdentifier(Variable.self)
        let table: SeriesTable<Variable>
        if let existing = seriesTables[id] {
            table = unsafeDowncast(existing, to: SeriesTable<Variable>.self)
        } else {
            table = SeriesTable<Variable>()
            seriesTables[id] = table
        }
        if let stored = table.entries[key] {
            return stored
        }
        if series.seriesId == 0 {
            series.seriesId = nextSeriesId
            nextSeriesId += 1
        }
        table.entries[key] = series
        return series
    }
}
