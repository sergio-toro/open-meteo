import Synchronization
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

private final class ThreadMappingCache {
    static let cacheSlotCount = 64
    static let tableSlotCount = 256

    struct Slot {
        var id: Int = -1
        var version: UInt64 = 0
        var snapshot: AnyObject? = nil
    }

    let cacheSlots: UnsafeMutablePointer<Slot>
    let tableSlots: UnsafeMutablePointer<Slot>

    init() {
        cacheSlots = .allocate(capacity: Self.cacheSlotCount)
        cacheSlots.initialize(repeating: Slot(), count: Self.cacheSlotCount)
        tableSlots = .allocate(capacity: Self.tableSlotCount)
        tableSlots.initialize(repeating: Slot(), count: Self.tableSlotCount)
    }

    deinit {
        cacheSlots.deinitialize(count: Self.cacheSlotCount)
        cacheSlots.deallocate()
        tableSlots.deinitialize(count: Self.tableSlotCount)
        tableSlots.deallocate()
    }
}

private let threadMappingCacheKey: pthread_key_t = {
    var key: pthread_key_t = 0
    #if canImport(Darwin)
    pthread_key_create(&key) { rawPtr in
        Unmanaged<ThreadMappingCache>.fromOpaque(rawPtr).release()
    }
    #else
    pthread_key_create(&key) { rawPtr in
        guard let rawPtr else { return }
        Unmanaged<ThreadMappingCache>.fromOpaque(rawPtr).release()
    }
    #endif
    return key
}()

@inline(__always)
private func currentThreadMappingCache() -> ThreadMappingCache {
    if let ptr = pthread_getspecific(threadMappingCacheKey) {
        return Unmanaged<ThreadMappingCache>.fromOpaque(ptr).takeUnretainedValue()
    }
    let cache = ThreadMappingCache()
    pthread_setspecific(threadMappingCacheKey, Unmanaged.passRetained(cache).toOpaque())
    return cache
}

private let nextDerivedMappingCacheId = Atomic<Int>(0)
private let nextDerivedMappingTableId = Atomic<Int>(0)

/// Derived variable mappings shared between locations and requests.
///
/// Derivers are created for every location, but build the same mapping graph for each of them. Building it parses
/// variable names and allocates the graph for every variable, model and location. A deriver whose mappings do not
/// depend on the location keeps them in a table of this cache instead. A table holds the mappings of one reader type
/// and configuration, which must contain everything else the mappings depend on.
final class DerivedMappingCache<Configuration: Hashable & Sendable, Key: Hashable & Sendable>: Sendable {
    private struct TableKey: Hashable, Sendable {
        let reader: ObjectIdentifier
        let configuration: Configuration
    }

    private final class Snapshot: @unchecked Sendable {
        let owners: [DerivedMappingTable<Key>]
        let rawMap: [TableKey: UnsafeMutableRawPointer]

        init(tables: [TableKey: DerivedMappingTable<Key>]) {
            var owners = [DerivedMappingTable<Key>]()
            var rawMap = [TableKey: UnsafeMutableRawPointer]()
            owners.reserveCapacity(tables.count)
            rawMap.reserveCapacity(tables.count)
            for (k, v) in tables {
                owners.append(v)
                rawMap[k] = Unmanaged.passUnretained(v).toOpaque()
            }
            self.owners = owners
            self.rawMap = rawMap
        }
    }

    private struct State {
        var tables = [TableKey: DerivedMappingTable<Key>]()
        var snapshot = Snapshot(tables: [:])
        var version: UInt64 = 1
    }

    private let cacheId = nextDerivedMappingCacheId.wrappingAdd(1, ordering: .relaxed).oldValue
    private let publishedVersion = Atomic<UInt64>(1)
    private let state = Mutex<State>(State())

    /// Variables, including pressure and height levels, come from requests. Further mappings are built but not stored.
    let maximumMappingsPerTable: Int

    init(maximumMappingsPerTable: Int = 4096) {
        self.maximumMappingsPerTable = maximumMappingsPerTable
    }

    /// Table for derivers with the same reader type and configuration.
    func table<Reader>(reader: Reader.Type, configuration: Configuration) -> DerivedMappingTable<Key> {
        let key = TableKey(reader: ObjectIdentifier(Reader.self), configuration: configuration)
        let version = publishedVersion.load(ordering: .acquiring)
        let tls = currentThreadMappingCache()
        let slotPtr = tls.cacheSlots + (cacheId & (ThreadMappingCache.cacheSlotCount - 1))
        if slotPtr.pointee.id == cacheId && slotPtr.pointee.version == version,
           let obj = slotPtr.pointee.snapshot {
            let snapshot = unsafeDowncast(obj, to: Snapshot.self)
            if let ptr = snapshot.rawMap[key] {
                return withExtendedLifetime(snapshot) {
                    Unmanaged<DerivedMappingTable<Key>>.fromOpaque(ptr).takeUnretainedValue()
                }
            }
        }
        let (table, newVersion, newSnapshot) = state.withLock { state -> (DerivedMappingTable<Key>, UInt64, Snapshot) in
            if let existing = state.tables[key] {
                return (existing, state.version, state.snapshot)
            }
            let table = DerivedMappingTable<Key>(maximumMappings: maximumMappingsPerTable)
            state.tables[key] = table
            let snapshot = Snapshot(tables: state.tables)
            state.snapshot = snapshot
            state.version &+= 1
            publishedVersion.store(state.version, ordering: .releasing)
            return (table, state.version, snapshot)
        }
        slotPtr.pointee.id = cacheId
        slotPtr.pointee.version = newVersion
        slotPtr.pointee.snapshot = newSnapshot
        return table
    }
}

/// Mappings of one reader type and configuration by variable, including variables without a mapping.
///
/// All mappings of a table have the same variable type, because tables are keyed by reader type.
final class DerivedMappingTable<Key: Hashable & Sendable>: Sendable {
    /// Mappings are immutable and capture no location, so they can be shared between tasks.
    private final class Entry<Variable>: @unchecked Sendable {
        let mapping: DerivedMapping<Variable>?

        init(mapping: DerivedMapping<Variable>?) {
            self.mapping = mapping
        }
    }

    private final class Snapshot: @unchecked Sendable {
        let owners: [any AnyObject & Sendable]
        let rawMap: [Key: UnsafeMutableRawPointer]

        init(mappings: [Key: any AnyObject & Sendable]) {
            var owners = [any AnyObject & Sendable]()
            var rawMap = [Key: UnsafeMutableRawPointer]()
            owners.reserveCapacity(mappings.count)
            rawMap.reserveCapacity(mappings.count)
            for (k, v) in mappings {
                owners.append(v)
                rawMap[k] = Unmanaged.passUnretained(v as AnyObject).toOpaque()
            }
            self.owners = owners
            self.rawMap = rawMap
        }
    }

    private struct State {
        var mappings = [Key: any AnyObject & Sendable]()
        var snapshot = Snapshot(mappings: [:])
        var version: UInt64 = 1
    }

    private let tableId = nextDerivedMappingTableId.wrappingAdd(1, ordering: .relaxed).oldValue
    private let publishedVersion = Atomic<UInt64>(1)
    private let state = Mutex<State>(State())
    private let maximumMappings: Int

    init(maximumMappings: Int) {
        self.maximumMappings = maximumMappings
    }

    /// Return the stored mapping or build and store it. `build` runs without holding the lock.
    func mapping<Variable>(for key: Key, build: () -> DerivedMapping<Variable>?) -> DerivedMapping<Variable>? {
        let version = publishedVersion.load(ordering: .acquiring)
        let tls = currentThreadMappingCache()
        let slotPtr = tls.tableSlots + (tableId & (ThreadMappingCache.tableSlotCount - 1))
        if slotPtr.pointee.id == tableId && slotPtr.pointee.version == version,
           let obj = slotPtr.pointee.snapshot {
            let snapshot = unsafeDowncast(obj, to: Snapshot.self)
            if let ptr = snapshot.rawMap[key] {
                return withExtendedLifetime(snapshot) {
                    Unmanaged<Entry<Variable>>.fromOpaque(ptr).takeUnretainedValue().mapping
                }
            }
        }
        let lockedLookup = state.withLock { state -> (entry: (any AnyObject & Sendable)?, version: UInt64, snapshot: Snapshot) in
            (state.mappings[key], state.version, state.snapshot)
        }
        slotPtr.pointee.id = tableId
        slotPtr.pointee.version = lockedLookup.version
        slotPtr.pointee.snapshot = lockedLookup.snapshot
        if let entry = lockedLookup.entry {
            return unsafeDowncast(entry, to: Entry<Variable>.self).mapping
        }
        let entry = Entry(mapping: build())
        if let updated = state.withLock({ state -> (UInt64, Snapshot)? in
            guard state.mappings.count < maximumMappings else {
                return nil
            }
            if state.mappings[key] == nil {
                state.mappings[key] = entry
                let snapshot = Snapshot(mappings: state.mappings)
                state.snapshot = snapshot
                state.version &+= 1
                publishedVersion.store(state.version, ordering: .releasing)
            }
            return (state.version, state.snapshot)
        }) {
            slotPtr.pointee.id = tableId
            slotPtr.pointee.version = updated.0
            slotPtr.pointee.snapshot = updated.1
        }
        return entry.mapping
    }
}
