import Synchronization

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
