import Synchronization

/// Time series of grid cells, shared by the locations of one API request that resolve to the same grid cell.
///
/// Requests with many nearby locations often select the same cell of coarse models several times. Each location would
/// otherwise read and interpolate the same series again and keep its own copy until it is written.
///
/// Create one pool per request. Readers register their cell when they are created and release it once their location is written.
final class GridCellSeriesPool: Sendable {
    struct Key: Hashable {
        /// Type of the cached reader, including domain and variable types
        let reader: ObjectIdentifier
        let domain: DomainRegistry
        let position: Int
        /// Bit patterns of the coordinates used for interpolation. Remapped readers may use other coordinates for the same position
        let latitude: UInt32
        let longitude: UInt32
    }

    private let cells = Mutex([Key: AnyObject]())

    /// Get the series of a cell and register one more user
    func register<SeriesKey: Hashable & Sendable>(_ key: Key, seriesKey: SeriesKey.Type) -> GridCellSeries<SeriesKey> {
        let cell = cells.withLock { cells in
            if let cell = cells[key] as? GridCellSeries<SeriesKey> {
                return cell
            }
            let cell = GridCellSeries<SeriesKey>()
            cells[key] = cell
            return cell
        }
        cell.register()
        return cell
    }
}

/// Series of one grid cell. Freed once the last registered user releases it
final class GridCellSeries<Key: Hashable & Sendable>: Sendable {
    private struct State {
        var series = [Key: DataAndUnit]()
        var users = 0
    }

    private let state = Mutex(State())

    fileprivate func register() {
        state.withLock { $0.users += 1 }
    }

    /// True if more than one reader uses this cell. Otherwise there is nothing to share
    var isShared: Bool {
        state.withLock { $0.users > 1 }
    }

    func get(_ key: Key) -> DataAndUnit? {
        state.withLock { $0.series[key] }
    }

    func insert(_ key: Key, _ data: DataAndUnit) {
        state.withLock { $0.series[key] = data }
    }

    /// Remove one user. The last one frees all series
    func release() {
        state.withLock { state in
            state.users -= 1
            if state.users <= 0 {
                state.series.removeAll()
            }
        }
    }
}
