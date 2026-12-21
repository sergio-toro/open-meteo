import Foundation

/// A generic reader that caches all file system reads
final class GenericReaderCached<Domain: GenericDomain, Variable: GenericVariable>: GenericReaderProtocol where Variable: Hashable {
    private var cache: [VariableAndTime: DataAndUnit]
    private var prefetched: Set<VariableAndTime>
    private let pool: GridCellSeriesPool?
    private let cellKey: GridCellSeriesPool.Key?
    private var cell: GridCellSeries<VariableAndTime>?
    let reader: GenericReader<Domain, Variable>

    /// Used as key for cache
    struct VariableAndTime: Hashable {
        let variable: Variable
        let time: TimerangeDtAndSettings
    }

    /// Elevation of the grid point
    var modelElevation: ElevationOrSea {
        return reader.modelElevation
    }

    /// The desired elevation. Used to correct temperature forecasts
    var targetElevation: Float {
        return reader.targetElevation
    }

    /// Latitude of the grid point
    var modelLat: Float {
        return reader.modelLat
    }

    /// Longitude of the grid point
    var modelLon: Float {
        return reader.modelLon
    }

    /// Domain used by the underlying reader
    var domain: Domain {
        return reader.domain
    }

    var modelDtSeconds: Int {
        return reader.modelDtSeconds
    }

    public init(reader: GenericReader<Domain, Variable>) {
        self.reader = reader
        self.cache = .init()
        self.prefetched = .init()
        if let pool = reader.gridCellPool {
            let key = GridCellSeriesPool.Key(
                reader: ObjectIdentifier(Self.self),
                domain: reader.domain.domainRegistry,
                position: reader.position,
                latitude: reader.modelLat.bitPattern,
                longitude: reader.modelLon.bitPattern,
                run: reader.run?.date ?? 0
            )
            self.pool = pool
            self.cellKey = key
            self.cell = pool.register(key, seriesKey: VariableAndTime.self)
        } else {
            self.pool = nil
            self.cellKey = nil
            self.cell = nil
        }
    }

    deinit {
        if let cell, let key = cellKey, cell.release() {
            pool?.remove(key)
        }
    }

    func get(variable: Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let key = VariableAndTime(variable: variable, time: time)
        if !cache.isEmpty, let value = cache[key] {
            return value
        }
        if let cell, cell.everShared {
            if let shared = cell.get(key) {
                return resolveFromCell(shared, key: key, isElevationCorrectable: variable.isElevationCorrectable)
            }
            let raw = try await reader.readAndInterpolateGridCell(variable: variable, time: time)
            if cell.isShared {
                cell.insert(key, raw)
                return resolveFromCell(raw, key: key, isElevationCorrectable: variable.isElevationCorrectable)
            }
            let result = reader.correctElevation(raw, isElevationCorrectable: variable.isElevationCorrectable)
            insertLocal(key, result)
            return result
        }
        let data = try await reader.get(variable: variable, time: time)
        insertLocal(key, data)
        return data
    }

    private func resolveFromCell(_ shared: DataAndUnit, key: VariableAndTime, isElevationCorrectable: Bool) -> DataAndUnit {
        guard isElevationCorrectable, shared.unit == .celsius, reader.appliesElevationCorrection else {
            return shared
        }
        let corrected = reader.correctElevation(shared, isElevationCorrectable: true)
        insertLocal(key, corrected)
        return corrected
    }

    private func insertLocal(_ key: VariableAndTime, _ data: DataAndUnit) {
        if cache.isEmpty {
            // Requests read tens of raw variables per reader. Avoid growing the table in many small steps.
            cache.reserveCapacity(Self.initialCapacity)
        }
        cache[key] = data
    }

    /// Capacity reserved on the first read
    static var initialCapacity: Int { 48 }

    /// Free all cached series. Called once a location is written to keep memory low for requests with many locations
    func releaseCache() {
        cache.removeAll()
        prefetched.removeAll()
        if let cell, let key = cellKey {
            self.cell = nil
            if cell.release() {
                pool?.remove(key)
            }
        }
    }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        return try await reader.getStatic(type: type)
    }

    func prefetchData(variable: Variable, time: TimerangeDtAndSettings) async throws {
        let key = VariableAndTime(variable: variable, time: time)
        if let cell, cell.everShared {
            guard !cell.containsSeriesOrPrefetched(key) else {
                return
            }
            try await reader.prefetchData(variable: variable, time: time)
            cell.markPrefetched(key)
            return
        }
        guard cache[key] == nil, !prefetched.contains(key) else {
            return
        }
        try await reader.prefetchData(variable: variable, time: time)
        prefetched.insert(key)
    }
}
