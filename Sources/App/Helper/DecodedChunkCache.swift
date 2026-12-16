import Foundation
import Synchronization

/// Decoded time series of neighbouring grid cells, shared by all locations of one API request.
///
/// Time series files compress `chunknLocations` neighbouring cells of one grid row into one chunk. Requests with
/// many nearby locations would otherwise decode the same chunk again for every location and variable.
/// Entries are removed in insertion order once `maxBytes` is exceeded.
///
/// Create one cache per request. Locations of a request are read one after another, but the cache is thread safe.
final class DecodedChunkCache: Sendable {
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

        func hash(into hasher: inout Hasher) {
            hasher.combine(variable)
            hasher.combine(segmentStart &+ timeChunk &<< 36 &+ fileTime.lowerBound &<< 24 &+ ensembleMember &<< 56 &+ previousDay &<< 20)
        }
    }

    private struct State {
        var entries = [Key: [Float]]()
        /// Keys in insertion order. Entries before `oldest` were already removed.
        var order = [Key]()
        var oldest = 0
        var bytes = 0
    }

    private let state = Mutex(State())

    /// Upper bound for the decoded data kept in memory
    let maxBytes: Int

    static let defaultMaxBytes = (ProcessInfo.processInfo.environment["DECODED_CHUNK_CACHE_MB"].flatMap(Int.init) ?? 64) * 1024 * 1024

    init(maxBytes: Int = DecodedChunkCache.defaultMaxBytes) {
        self.maxBytes = maxBytes
    }

    func get(_ key: Key) -> [Float]? {
        state.withLock { $0.entries[key] }
    }

    func insert(_ key: Key, _ data: [Float]) {
        let size = data.count * MemoryLayout<Float>.stride
        state.withLock { state in
            guard state.entries[key] == nil else {
                return
            }
            state.entries[key] = data
            state.order.append(key)
            state.bytes += size
            while state.bytes > maxBytes, state.oldest < state.order.count {
                if let removed = state.entries.removeValue(forKey: state.order[state.oldest]) {
                    state.bytes -= removed.count * MemoryLayout<Float>.stride
                }
                state.oldest += 1
            }
            if state.oldest >= 1024, state.oldest * 2 >= state.order.count {
                state.order.removeFirst(state.oldest)
                state.oldest = 0
            }
        }
    }

    /// File name and directory of a variable, resolved once per request
    struct Series: @unchecked Sendable {
        let file: String
        let directory: OmFileSystemManager.SeriesDirectory?
    }

    struct SeriesKey<Variable: Hashable & Sendable>: Hashable, Sendable {
        let domain: Int
        let member: Int
        let previousDay: Int
        let variable: Variable

        func hash(into hasher: inout Hasher) {
            hasher.combine(variable)
            hasher.combine(domain &+ member &* 4096 &+ previousDay &<< 32)
        }
    }

    private final class SeriesTable<Variable: Hashable & Sendable>: @unchecked Sendable {
        var entries = [SeriesKey<Variable>: Series]()
    }

    private let tables = Mutex<[ObjectIdentifier: any AnyObject & Sendable]>([:])

    func series<Variable: Hashable & Sendable>(_ key: SeriesKey<Variable>) -> Series? {
        tables.withLock { tables in
            guard let table = tables[ObjectIdentifier(Variable.self)] else { return nil }
            return unsafeDowncast(table, to: SeriesTable<Variable>.self).entries[key]
        }
    }

    func insert<Variable: Hashable & Sendable>(_ key: SeriesKey<Variable>, _ series: Series) {
        tables.withLock { tables in
            let id = ObjectIdentifier(Variable.self)
            let table: SeriesTable<Variable>
            if let existing = tables[id] {
                table = unsafeDowncast(existing, to: SeriesTable<Variable>.self)
            } else {
                table = SeriesTable<Variable>()
                tables[id] = table
            }
            table.entries[key] = series
        }
    }

    /// Number of bytes currently held
    var bytes: Int {
        state.withLock { $0.bytes }
    }
}
