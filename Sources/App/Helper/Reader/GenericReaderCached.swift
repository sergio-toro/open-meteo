import Foundation

/// A generic reader that caches all file system reads
final class GenericReaderCached<Domain: GenericDomain, Variable: GenericVariable>: GenericReaderProtocol where Variable: Hashable {
    private var cache: [VariableAndTime: DataAndUnit]
    private var prefetched: Set<VariableAndTime>
    let reader: GenericReader<Domain, Variable>
    /// Series shared with readers of other locations in the same grid cell. Nil once released
    private var gridCell: GridCellSeries<VariableAndTime>?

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

    /// - Parameter gridCells: Share series with the readers of other locations of the same request that resolve to the same grid cell
    public init(reader: GenericReader<Domain, Variable>, gridCells: GridCellSeriesPool? = nil) {
        self.reader = reader
        self.gridCell = gridCells?.register(.init(
            reader: ObjectIdentifier(Self.self),
            domain: reader.domain.domainRegistry,
            position: reader.position,
            latitude: reader.modelLat.bitPattern,
            longitude: reader.modelLon.bitPattern
        ), seriesKey: VariableAndTime.self)
        self.cache = .init()
        self.prefetched = .init()
    }

    func get(variable: Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        if let value = cache[VariableAndTime(variable: variable, time: time)] {
            return value
        }
        let data: DataAndUnit
        if let gridCell, gridCell.isShared {
            let key = VariableAndTime(variable: variable, time: time)
            let cellData: DataAndUnit
            if let shared = gridCell.get(key) {
                cellData = shared
            } else {
                cellData = try await reader.readAndInterpolateGridCell(variable: variable, time: time)
                gridCell.insert(key, cellData)
            }
            data = reader.correctElevation(cellData, isElevationCorrectable: variable.isElevationCorrectable)
        } else {
            data = try await reader.get(variable: variable, time: time)
        }
        cache[VariableAndTime(variable: variable, time: time)] = data
        return data
    }

    /// Free all cached series. Called once a location is written to keep memory low for requests with many locations
    func releaseCache() {
        cache.removeAll()
        prefetched.removeAll()
        gridCell?.release()
        gridCell = nil
    }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        return try await reader.getStatic(type: type)
    }

    func prefetchData(variable: Variable, time: TimerangeDtAndSettings) async throws {
        let key = VariableAndTime(variable: variable, time: time)
        guard cache[key] == nil, !prefetched.contains(key) else {
            return
        }
        try await reader.prefetchData(variable: variable, time: time)
        prefetched.insert(key)
    }
}
