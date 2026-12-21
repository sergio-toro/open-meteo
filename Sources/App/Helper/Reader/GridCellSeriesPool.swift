import Foundation

/// Per-request pool of raw, un-elevation-corrected time series shared by readers in the same grid cell.
///
/// Multi-location requests frequently map several nearby coordinates into the same cell of a coarser model
/// (e.g. GFS 0.25°, ECMWF IFS 0.25°, ARPEGE 0.1°, ICON-EU / ICON-Global). Instead of reading, interpolating
/// and caching the same series for each location, readers sharing a cell reuse one `GridCellSeries`.
/// Elevation correction (the only step depending on the requested coordinate's elevation) is still applied per reader.
///
/// Created inside `GenericReaderOptions.init` so every API request gets its own isolated pool without locks.
/// Locations of a request are read sequentially.
final class GridCellSeriesPool: @unchecked Sendable {
    struct Key: Hashable {
        let reader: ObjectIdentifier
        let domain: DomainRegistry
        let position: Int
        /// Output coordinates affect temporal interpolation of solar radiation
        let latitude: UInt32
        let longitude: UInt32
        /// Selected model run date (0 if nil / latest)
        let run: Int

        func hash(into hasher: inout Hasher) {
            hasher.combine(reader)
            hasher.combine((position &<< 12) &+ domain.caseIndex)
            hasher.combine(UInt64(latitude) | (UInt64(longitude) &<< 32))
            hasher.combine(run)
        }
    }

    private var cells = [Key: AnyObject]()

    /// Get the series table for a grid cell and register one more reader using it.
    func register<SeriesKey: Hashable>(_ key: Key, seriesKey: SeriesKey.Type) -> GridCellSeries<SeriesKey> {
        let cell: GridCellSeries<SeriesKey>
        if let existing = cells[key] as? GridCellSeries<SeriesKey> {
            cell = existing
        } else {
            cell = GridCellSeries<SeriesKey>()
            cells[key] = cell
        }
        cell.register()
        return cell
    }

    /// Drop a cell once its last registered reader has released it.
    func remove(_ key: Key) {
        cells.removeValue(forKey: key)
    }

    /// Number of currently tracked cells.
    var count: Int {
        cells.count
    }
}

/// Shared series cache for a single grid cell within one request.
/// Freed as soon as the last registered reader releases it.
final class GridCellSeries<Key: Hashable>: @unchecked Sendable {
    private var series = [Key: DataAndUnit]()
    private var prefetched = Set<Key>()
    private(set) var users = 0
    /// Remains true once more than one reader has registered for this cell until the last user releases it.
    /// Ensures the final remaining reader still reuses series populated by earlier readers.
    private(set) var everShared = false

    fileprivate func register() {
        users += 1
        if users > 1 {
            everShared = true
        }
    }

    /// True if more than one reader currently holds a reference to this cell.
    var isShared: Bool {
        users > 1
    }

    func get(_ key: Key) -> DataAndUnit? {
        series[key]
    }

    func insert(_ key: Key, _ data: DataAndUnit) {
        if series.isEmpty {
            series.reserveCapacity(48)
        }
        series[key] = data
    }

    func containsSeriesOrPrefetched(_ key: Key) -> Bool {
        series[key] != nil || prefetched.contains(key)
    }

    func markPrefetched(_ key: Key) {
        prefetched.insert(key)
    }

    /// Remove one user. Returns true and frees all series when the last user releases.
    func release() -> Bool {
        users -= 1
        if users <= 0 {
            series.removeAll()
            prefetched.removeAll()
            everShared = false
            return true
        }
        return false
    }
}
