import Foundation
@preconcurrency import OmFileFormat
import OmFileIO
import OmTime

/// Request-scoped deduplicator used while constructing `PreparedModelPlan`s for a single API request.
///
/// Created on the stack of `WeatherApiController.query` and shared across the candidate domains of the
/// request. It holds no global state, requires no locks or background timers, and disappears with the
/// request once streaming finishes.
final class RequestPlanContext {
    /// Upper bound for decoded spatial segments kept by all prepared domains of one request.
    static let defaultMaxSlabBytes: Int = {
        if let mb = ProcessInfo.processInfo.environment["PLAN_MAX_SLAB_MB"].flatMap(Int.init), mb >= 0 {
            return mb * 1024 * 1024
        }
        return 64 * 1024 * 1024
    }()

    /// Benchmark switches (temporary, wip only): PLAN_RETAIN=0 reads every payload through the directory,
    /// PLAN_ABSENT=0 reads absent series as NaN arrays through the normal interpolation path.
    static let retainPayloads = ProcessInfo.processInfo.environment["PLAN_RETAIN"] != "0"
    static let absentShortcut = ProcessInfo.processInfo.environment["PLAN_ABSENT"] != "0"

    let maxSlabBytes: Int
    /// Bytes of decoded spatial segments currently held by the prepared domains of this request.
    fileprivate(set) var slabBytes = 0

    init(maxSlabBytes: Int = RequestPlanContext.defaultMaxSlabBytes) {
        self.maxSlabBytes = maxSlabBytes
    }

    private struct StaticFileKey: Hashable {
        let domain: DomainRegistry
        let type: ReaderStaticVariable
    }

    private struct SeriesDirectoryKey: Hashable {
        let domain: DomainRegistry
        let variable: String
        let ensembleMember: Int
        let previousDay: Int
    }

    private var nativeDomains = [IconNativeDomains: Result<IconNativeDomain, any Error>]()
    private var staticFiles = [StaticFileKey: (any OmFileReaderArrayProtocol<Float>)?]()
    private var seriesDirectories = [SeriesDirectoryKey: OmFileSystemManager.SeriesDirectory?]()

    func loadNativeDomain(_ definition: IconNativeDomains) async throws -> IconNativeDomain {
        if let cached = nativeDomains[definition] {
            return try cached.get()
        }
        do {
            let loaded = try await definition.load()
            nativeDomains[definition] = .success(loaded)
            return loaded
        } catch {
            nativeDomains[definition] = .failure(error)
            throw error
        }
    }

    func getStaticFile(domain: some GenericDomain, type: ReaderStaticVariable) async -> (any OmFileReaderArrayProtocol<Float>)? {
        guard let staticRegistry = domain.domainRegistryStatic else {
            return nil
        }
        let key = StaticFileKey(domain: staticRegistry, type: type)
        if let existing = staticFiles[key] {
            return existing
        }
        let resolved = await domain.getStaticFile(type: type)
        staticFiles[key] = .some(resolved)
        return resolved
    }

    func getSeriesDirectory(
        domain: DomainRegistry,
        variable: String,
        ensembleMember: Int,
        previousDay: Int
    ) async throws -> OmFileSystemManager.SeriesDirectory? {
        let key = SeriesDirectoryKey(
            domain: domain,
            variable: variable,
            ensembleMember: ensembleMember,
            previousDay: previousDay
        )
        if let existing = seriesDirectories[key] {
            return existing
        }
        let resolved = try await OmFileSystemManager.instance.getSeriesDirectory(
            domain: domain,
            variable: variable,
            ensembleMember: ensembleMember,
            previousDay: previousDay
        )
        seriesDirectories[key] = .some(resolved)
        return resolved
    }
}

/// Request-scoped prepared state for one `(Domain, Variable)` source.
///
/// Resolves location-independent resources once per request:
/// - run availability validation (`options.validateRun`),
/// - static terrain and soil-type readers (`HSURF.om`, lazy `soil_type.om`),
/// - per-variable `SeriesDirectory` and opened `.om` chunk/year/master/rolling readers,
/// - copy-on-write all-NaN buffers for absent series (skipping redundant NaN interpolation),
/// - deterministic liveness-scheduled spatial segment buffers across coordinates sharing an `.om` chunk.
final class PreparedDomain<Domain: GenericDomain, Variable: GenericVariable> {
    struct SeriesKey: Hashable {
        let variable: Variable
        let ensembleMember: Int
        let previousDay: Int
    }

    struct SlabKey: Hashable {
        let seriesSlotId: Int
        let timeChunk: Int
        let segmentStart: Int
        let fileLower: Int
        let fileUpper: Int
    }

    private enum OpenedPayloadState {
        case present(OmFileLocalRemoteOmReader)
        case missing
    }

    final class PreparedSeriesDirectory {
        private enum PayloadSlot: Hashable {
            case chunk(Int)
            case year(Int)
            case master
            case rolling
        }

        let slotId: Int
        let directory: OmFileSystemManager.SeriesDirectory
        private var payloads = [PayloadSlot: OpenedPayloadState]()

        init(slotId: Int, directory: OmFileSystemManager.SeriesDirectory) {
            self.slotId = slotId
            self.directory = directory
        }

        func withChunk<R>(index: Int, fn: (OmFileLocalRemoteOmReader) async throws -> R) async throws -> R? {
            if let local = directory.local, !local.index.chunkRange.isEmpty, index >= local.index.chunkRange.upperBound {
                return nil
            }
            return try await withPayload(.chunk(index), fn: fn)
        }

        func withYear<R>(year: Int, fn: (OmFileLocalRemoteOmReader) async throws -> R) async throws -> R? {
            try await withPayload(.year(year), fn: fn)
        }

        func withMaster<R>(fn: (OmFileLocalRemoteOmReader) async throws -> R) async throws -> R? {
            try await withPayload(.master, fn: fn)
        }

        func withRolling<R>(fn: (OmFileLocalRemoteOmReader) async throws -> R) async throws -> R? {
            try await withPayload(.rolling, fn: fn)
        }

        /// Read through the series directory, which retries once on a reopened file after ESTALE/EIO
        /// and falls back from a missing local file to its remote copy.
        private func withDirectory<R>(_ slot: PayloadSlot, fn: (OmFileLocalRemoteOmReader) async throws -> R) async throws -> R? {
            switch slot {
            case .chunk(let index):
                return try await directory.withChunk(index: index, payloadType: OmFileType.self, fn: fn)
            case .year(let year):
                return try await directory.withYear(year: year, payloadType: OmFileType.self, fn: fn)
            case .master:
                return try await directory.withMaster(payloadType: OmFileType.self, fn: fn)
            case .rolling:
                return try await directory.withRolling(payloadType: OmFileType.self, fn: fn)
            }
        }

        /// Local payloads are opened once per request and kept for its duration. A stale read
        /// (file replaced on shared storage) drops the retained payload and repeats the read through
        /// the directory, so it gets the same single retry on a reopened file as an uncached read.
        /// Remote payloads always take the directory path.
        private func withPayload<R>(_ slot: PayloadSlot, fn: (OmFileLocalRemoteOmReader) async throws -> R) async throws -> R? {
            guard directory.remote == nil, RequestPlanContext.retainPayloads else {
                return try await withDirectory(slot, fn: fn)
            }
            let omFile: OmFileLocalRemoteOmReader
            switch payloads[slot] {
            case .missing:
                return nil
            case .present(let retained):
                omFile = retained
            case nil:
                guard let opened = try await withDirectory(slot, fn: { $0 }) else {
                    payloads[slot] = .missing
                    return nil
                }
                payloads[slot] = .present(opened)
                omFile = opened
            }
            do {
                return try await fn(omFile)
            } catch where error.isStaleFileRead {
                payloads.removeValue(forKey: slot)
                return try await withDirectory(slot, fn: fn)
            }
        }
    }

    enum PreparedSeries {
        case absent
        case directory(PreparedSeriesDirectory)
        case runFile(OmFileType, OmFileLocalRemoteOmReader?)
    }

    let domain: Domain
    let splitter: OmFileSplitter
    let run: IsoDateTime?
    let elevationFile: (any OmFileReaderArrayProtocol<Float>)?
    private let context: RequestPlanContext

    private var soilTypeLoaded = false
    private var soilTypeFile: (any OmFileReaderArrayProtocol<Float>)?

    private var nextSeriesSlotId = 0
    private var seriesTable = [SeriesKey: PreparedSeries]()
    private var nanBuffers = [Int: [Float]]()

    /// Exact spatial-segment liveness across bound coordinates:
    /// - `firstBoundLocation[segmentStart]` records the first `locationIndex` touching `segmentStart`.
    /// - `lastSharedLocation[segmentStart]` is populated iff >= 2 distinct locations touch `segmentStart`,
    ///   storing the final `locationIndex` that can ever read from `segmentStart`.
    private var firstBoundLocation = [Int: Int]()
    private var lastSharedLocation = [Int: Int]()
    private var slabsByEndLocation = [Int: [SlabKey]]()
    private var activeSlabs = [SlabKey: [Float]]()
    private var slabFifo = [SlabKey]()
    private var slabFifoHead = 0
    /// Bytes held by this domain; the request-wide budget is `RequestPlanContext.maxSlabBytes`.
    private(set) var activeSlabBytes = 0

    /// Diagnostic counters for unit tests verifying single-resolution and liveness invariants.
    private(set) var resolvedSeriesCount = 0
    private(set) var wideSegmentDecodeCount = 0

    init(
        domain: Domain,
        options: GenericReaderOptions,
        context: RequestPlanContext
    ) async throws {
        try await options.validateRun(domain: domain)
        self.domain = domain
        self.splitter = OmFileSplitter(domain)
        self.run = options.run
        self.context = context
        self.elevationFile = await context.getStaticFile(domain: domain, type: .elevation)
    }

    private func recordBoundPosition(_ position: Int, locationIndex: Int) {
        guard splitter.nMembers <= 1, splitter.nx > 0, context.maxSlabBytes > 0 else { return }
        let x = position % splitter.nx
        let segmentStart = position - x % splitter.chunknLocations
        if let first = firstBoundLocation[segmentStart] {
            if first != locationIndex {
                let previous = lastSharedLocation[segmentStart] ?? first
                if locationIndex > previous {
                    lastSharedLocation[segmentStart] = locationIndex
                }
            }
        } else {
            firstBoundLocation[segmentStart] = locationIndex
        }
    }

    /// Bind this prepared domain to a coordinate `(lat, lon)`, returning `nil` if outside the grid.
    func bind(
        lat: Float,
        lon: Float,
        elevation: Float,
        mode: GridSelectionMode,
        locationIndex: Int
    ) async throws -> BoundDomainReader<Domain, Variable>? {
        guard let gridpoint = try await domain.grid.findPoint(
            lat: lat,
            lon: lon,
            elevation: elevation,
            elevationFile: elevationFile,
            mode: mode
        ) else {
            return nil
        }
        recordBoundPosition(gridpoint.gridpoint, locationIndex: locationIndex)
        let coords = domain.grid.getCoordinates(gridpoint: gridpoint.gridpoint)
        let targetElevation = elevation.isNaN ? gridpoint.gridElevation.numeric : elevation
        return BoundDomainReader(
            prepared: self,
            position: gridpoint.gridpoint,
            modelElevation: gridpoint.gridElevation,
            targetElevation: targetElevation,
            modelLat: coords.latitude,
            modelLon: coords.longitude,
            locationIndex: locationIndex
        )
    }

    /// Bind this prepared domain to an already-known grid cell index (e.g. bounding-box queries).
    func bind(
        position: Int,
        modelCoordinates: (latitude: Float, longitude: Float)? = nil,
        elevation: Float = .nan,
        locationIndex: Int
    ) async throws -> BoundDomainReader<Domain, Variable> {
        let modelElevation: ElevationOrSea
        if let elevationFile {
            modelElevation = try await domain.grid.readElevation(gridpoint: position, elevationFile: elevationFile)
        } else {
            modelElevation = .noData
        }
        recordBoundPosition(position, locationIndex: locationIndex)
        let coords = modelCoordinates ?? domain.grid.getCoordinates(gridpoint: position)
        let targetElevation = elevation.isNaN ? modelElevation.numeric : elevation
        return BoundDomainReader(
            prepared: self,
            position: position,
            modelElevation: modelElevation,
            targetElevation: targetElevation,
            modelLat: coords.latitude,
            modelLon: coords.longitude,
            locationIndex: locationIndex
        )
    }

    func getStaticFile(type: ReaderStaticVariable) async -> (any OmFileReaderArrayProtocol<Float>)? {
        switch type {
        case .elevation:
            return elevationFile
        case .soilType:
            if !soilTypeLoaded {
                soilTypeFile = await context.getStaticFile(domain: domain, type: .soilType)
                soilTypeLoaded = true
            }
            return soilTypeFile
        }
    }

    func sharedNaNBuffer(count: Int) -> [Float] {
        if let existing = nanBuffers[count] {
            return existing
        }
        let created = [Float](repeating: .nan, count: count)
        nanBuffers[count] = created
        return created
    }

    func resolveSeries(variable: Variable, time: TimerangeDtAndSettings) async throws -> PreparedSeries {
        let key = SeriesKey(
            variable: variable,
            ensembleMember: run == nil ? time.ensembleMember : 0,
            previousDay: run == nil ? time.previousDay : 0
        )
        if let existing = seriesTable[key] {
            return existing
        }
        resolvedSeriesCount += 1
        let fileName = variable.omFileName.file
        if let run {
            let file = OmFileType.run(domain: splitter.domain, variable: fileName, run: run)
            let payload: OmFileLocalRemoteOmReader?
            if OmFileSystemManager.instance.remoteFileSystem == nil {
                payload = try await OmFileSystemManager.instance.get(file: file)
            } else {
                payload = nil
            }
            let resolved = PreparedSeries.runFile(file, payload)
            seriesTable[key] = resolved
            return resolved
        }
        guard let directory = try await context.getSeriesDirectory(
            domain: splitter.domain,
            variable: fileName,
            ensembleMember: time.ensembleMember,
            previousDay: time.previousDay
        ) else {
            seriesTable[key] = .absent
            return .absent
        }
        let slotId = nextSeriesSlotId
        nextSeriesSlotId += 1
        let resolved = PreparedSeries.directory(PreparedSeriesDirectory(slotId: slotId, directory: directory))
        seriesTable[key] = resolved
        return resolved
    }

    /// Deterministically release all spatial segments whose last referencing location has finished streaming.
    func finishLocation(_ locationIndex: Int) {
        guard let keys = slabsByEndLocation.removeValue(forKey: locationIndex) else {
            return
        }
        for key in keys {
            removeSlab(key)
        }
    }

    private func removeSlab(_ key: SlabKey) {
        guard let removed = activeSlabs.removeValue(forKey: key) else { return }
        let bytes = removed.count * MemoryLayout<Float>.stride
        activeSlabBytes -= bytes
        context.slabBytes -= bytes
    }

    /// Keep a decoded segment until `endLocation` has been written. Segments of this domain are
    /// evicted oldest first when the request-wide budget is exhausted; if that is not enough
    /// (other domains hold the budget), the segment is not kept and later locations decode it again.
    private func insertSlab(_ key: SlabKey, data: [Float], endLocation: Int) {
        guard activeSlabs[key] == nil else { return }
        let bytes = data.count * MemoryLayout<Float>.stride
        guard bytes <= context.maxSlabBytes else { return }
        while context.slabBytes + bytes > context.maxSlabBytes, slabFifoHead < slabFifo.count {
            let victim = slabFifo[slabFifoHead]
            slabFifoHead += 1
            removeSlab(victim)
        }
        if slabFifoHead > 256, slabFifoHead * 2 >= slabFifo.count {
            slabFifo.removeFirst(slabFifoHead)
            slabFifoHead = 0
        }
        guard context.slabBytes + bytes <= context.maxSlabBytes else { return }
        activeSlabs[key] = data
        activeSlabBytes += bytes
        context.slabBytes += bytes
        slabFifo.append(key)
        slabsByEndLocation[endLocation, default: []].append(key)
    }

    func prefetch(
        variable: Variable,
        position: Int,
        level: Int,
        time: TimerangeDtAndSettings
    ) async throws {
        let series = try await resolveSeries(variable: variable, time: time)
        switch series {
        case .absent:
            return
        case .runFile:
            try await splitter.willNeed(
                variable: variable.omFileName.file,
                location: position..<position + 1,
                level: level,
                time: time,
                run: run
            )
        case .directory(let preparedDir):
            let directory = preparedDir.directory
            let indexTime = time.time.toIndexTime()
            let nTime = indexTime.count
            var start = indexTime.lowerBound

            if let masterTimeRange = splitter.masterTimeRange {
                let fileTime = TimerangeDt(range: masterTimeRange, dtSeconds: time.dtSeconds).toIndexTime()
                if let offsets = indexTime.intersect(fileTime: fileTime) {
                    _ = try await preparedDir.withMaster { omFile in
                        try await omFile.reader.willNeed3D(
                            ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                            location: position..<position + 1, level: level, timeOffsets: offsets
                        )
                        start = fileTime.upperBound
                    }
                }
            }
            if start >= indexTime.upperBound { return }

            if !directory.yearRange.isEmpty {
                let startYear = time.range.lowerBound.toComponents().year
                let endYear = time.range.upperBound.add(-1 * time.dtSeconds).toComponents().year
                for year in (startYear..<endYear + 1).clamped(to: directory.yearRange) {
                    let yeartime = TimerangeDt(start: Timestamp(year, 1, 1), to: Timestamp(year + 1, 1, 1), dtSeconds: time.dtSeconds)
                    let fileTime = yeartime.toIndexTime()
                    guard let offsets = indexTime.intersect(fileTime: fileTime) else { continue }
                    _ = try await preparedDir.withYear(year: year) { omFile in
                        try await omFile.reader.willNeed3D(
                            ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                            location: position..<position + 1, level: level, timeOffsets: offsets
                        )
                        start = fileTime.upperBound
                    }
                }
            }
            if start >= indexTime.upperBound { return }

            if splitter.nMembers > 1 {
                if try await preparedDir.withRolling(fn: { omFile -> Bool in
                    guard let fileTime = omFile.timeRangeDt,
                          let offsets = indexTime.intersect(fileTime: fileTime.toIndexTime()) else {
                        return true
                    }
                    try await omFile.reader.willNeed3D(
                        ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                        location: position..<position + 1, level: level, timeOffsets: offsets
                    )
                    return true
                }) == true {
                    return
                }
            }

            let subring = start..<indexTime.upperBound
            for timeChunk in subring.divideRoundedUp(divisor: splitter.nTimePerFile).clamped(to: directory.chunkRange) {
                let fileTime = timeChunk * splitter.nTimePerFile..<(timeChunk + 1) * splitter.nTimePerFile
                guard let offsets = subring.intersect(fileTime: fileTime) else { continue }
                _ = try await preparedDir.withChunk(index: timeChunk) { omFile in
                    try await omFile.reader.willNeed3D(
                        ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                        location: position..<position + 1, level: level, timeOffsets: offsets
                    )
                }
            }
        }
    }

    /// Read raw series if stored for the requested time window, returning `nil` when absent so
    /// callers can skip temporal interpolation and scaling over all-NaN arrays.
    func readIfPresent(
        variable: Variable,
        position: Int,
        locationIndex: Int,
        level: Int,
        time: TimerangeDtAndSettings
    ) async throws -> [Float]? {
        let series = try await resolveSeries(variable: variable, time: time)
        switch series {
        case .absent:
            guard RequestPlanContext.absentShortcut else {
                return [Float](repeating: .nan, count: time.time.count)
            }
            return nil
        case .runFile(let file, let retainedPayload):
            return try await readRunFile(
                file: file,
                retainedPayload: retainedPayload,
                variable: variable,
                position: position,
                level: level,
                time: time
            )
        case .directory(let preparedDir):
            return try await readSeriesDirectory(
                preparedDir: preparedDir,
                position: position,
                locationIndex: locationIndex,
                level: level,
                time: time
            )
        }
    }

    private func decodeRunPayload(
        from omFile: OmFileLocalRemoteOmReader,
        into out: inout [Float],
        variable: Variable,
        location: Range<Int>,
        level: Int,
        indexTime: Range<Int>,
        nTime: Int,
        dtSeconds: Int
    ) async throws {
        guard let run, let timestamps = omFile.timestamps else { return }
        let fullRunTime = TimerangeDt(
            start: min(run.toTimestamp(), timestamps[0]),
            to: timestamps[timestamps.count - 1].add(dtSeconds),
            dtSeconds: dtSeconds
        )
        guard let offsets = indexTime.intersect(fileTime: fullRunTime.toIndexTime()) else { return }

        if fullRunTime.count == timestamps.count {
            try await omFile.reader.read3D(
                into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                location: location, level: level, timeOffsets: offsets
            )
            return
        }

        var runData = [Float](repeating: .nan, count: fullRunTime.count)
        try await omFile.reader.read3D(
            into: &runData, ny: splitter.ny, nx: splitter.nx, nTime: fullRunTime.count, nMembers: splitter.nMembers,
            location: location, level: level, timeOffsets: (file: 0..<timestamps.count, array: 0..<timestamps.count)
        )
        for t in timestamps.enumerated().reversed() {
            guard let pos = fullRunTime.index(of: t.element), pos != t.offset else { continue }
            runData[pos] = runData[t.offset]
            runData[t.offset] = .nan
        }
        runData.interpolateInplace(
            type: variable.interpolation,
            time: fullRunTime,
            grid: domain.grid,
            locationRange: location
        )
        for (array, fileIdx) in zip(offsets.array, offsets.file) {
            out[array] = runData[fileIdx]
        }
    }

    private func readRunFile(
        file: OmFileType,
        retainedPayload: OmFileLocalRemoteOmReader?,
        variable: Variable,
        position: Int,
        level: Int,
        time: TimerangeDtAndSettings
    ) async throws -> [Float] {
        let indexTime = time.time.toIndexTime()
        let nTime = indexTime.count
        OmMetrics.memoryReadAllocated.wrappingAdd(nTime * MemoryLayout<Float>.stride, ordering: .relaxed)
        var out = [Float](repeating: .nan, count: nTime)
        let location = position..<position + 1

        if let retainedPayload {
            do {
                try await decodeRunPayload(
                    from: retainedPayload,
                    into: &out,
                    variable: variable,
                    location: location,
                    level: level,
                    indexTime: indexTime,
                    nTime: nTime,
                    dtSeconds: time.dtSeconds
                )
                return out
            } catch where error.isStaleFileRead {
                out = [Float](repeating: .nan, count: nTime)
            }
        }
        _ = try await OmFileSystemManager.instance.with(file: file) { omFile in
            try await decodeRunPayload(
                from: omFile,
                into: &out,
                variable: variable,
                location: location,
                level: level,
                indexTime: indexTime,
                nTime: nTime,
                dtSeconds: time.dtSeconds
            )
        }
        return out
    }

    private func readSeriesDirectory(
        preparedDir: PreparedSeriesDirectory,
        position: Int,
        locationIndex: Int,
        level: Int,
        time: TimerangeDtAndSettings
    ) async throws -> [Float]? {
        let directory = preparedDir.directory
        let indexTime = time.time.toIndexTime()
        let nTime = indexTime.count
        var start = indexTime.lowerBound

        if RequestPlanContext.absentShortcut,
           splitter.masterTimeRange == nil,
           directory.yearRange.isEmpty,
           splitter.nMembers <= 1,
           indexTime.divideRoundedUp(divisor: splitter.nTimePerFile).clamped(to: directory.chunkRange).isEmpty {
            return nil
        }

        OmMetrics.memoryReadAllocated.wrappingAdd(nTime * MemoryLayout<Float>.stride, ordering: .relaxed)
        var out = [Float](repeating: .nan, count: nTime)
        let location = position..<position + 1

        if let masterTimeRange = splitter.masterTimeRange {
            let fileTime = TimerangeDt(range: masterTimeRange, dtSeconds: time.dtSeconds).toIndexTime()
            if let offsets = indexTime.intersect(fileTime: fileTime) {
                _ = try await preparedDir.withMaster { omFile in
                    try await omFile.reader.read3D(
                        into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                        location: location, level: level, timeOffsets: offsets
                    )
                    start = fileTime.upperBound
                }
            }
        }

        if !directory.yearRange.isEmpty {
            let startYear = time.range.lowerBound.toComponents().year
            let endYear = time.range.upperBound.add(-1 * time.dtSeconds).toComponents().year
            for year in (startYear..<endYear + 1).clamped(to: directory.yearRange) {
                let yeartime = TimerangeDt(start: Timestamp(year, 1, 1), to: Timestamp(year + 1, 1, 1), dtSeconds: time.dtSeconds)
                let fileTime = yeartime.toIndexTime()
                guard let offsets = indexTime.intersect(fileTime: fileTime) else { continue }
                _ = try await preparedDir.withYear(year: year) { omFile in
                    try await omFile.reader.read3D(
                        into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                        location: location, level: level, timeOffsets: offsets
                    )
                    start = fileTime.upperBound
                }
            }
        }

        let delta = start - indexTime.lowerBound
        if start >= indexTime.upperBound {
            return out
        }

        if splitter.nMembers > 1 {
            if try await preparedDir.withRolling(fn: { omFile -> Bool in
                guard let fileTime = omFile.timeRangeDt,
                      let offsets = indexTime.intersect(fileTime: fileTime.toIndexTime()) else {
                    return true
                }
                try await omFile.reader.read3D(
                    into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                    location: location, level: level, timeOffsets: offsets
                )
                return true
            }) == true {
                return out
            }
        }

        let subring = start..<indexTime.upperBound
        for timeChunk in subring.divideRoundedUp(divisor: splitter.nTimePerFile).clamped(to: directory.chunkRange) {
            let fileTime = timeChunk * splitter.nTimePerFile..<(timeChunk + 1) * splitter.nTimePerFile
            guard let offsets = subring.intersect(fileTime: fileTime) else { continue }
            let adjustedOffsets = (file: offsets.file, array: offsets.array.add(delta))

            if splitter.nMembers <= 1, context.maxSlabBytes > 0 {
                let x = position % splitter.nx
                let segmentStart = position - x % splitter.chunknLocations
                if let endLocation = lastSharedLocation[segmentStart] {
                    try await readSharedChunkSegment(
                        preparedDir: preparedDir,
                        timeChunk: timeChunk,
                        position: position,
                        segmentStart: segmentStart,
                        locationIndex: locationIndex,
                        endLocation: endLocation,
                        level: level,
                        timeOffsets: adjustedOffsets,
                        into: &out,
                        nTime: nTime
                    )
                    continue
                }
            }

            _ = try await preparedDir.withChunk(index: timeChunk) { omFile in
                try await omFile.reader.read3D(
                    into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                    location: location, level: level, timeOffsets: adjustedOffsets
                )
            }
        }
        return out
    }

    private func readSharedChunkSegment(
        preparedDir: PreparedSeriesDirectory,
        timeChunk: Int,
        position: Int,
        segmentStart: Int,
        locationIndex: Int,
        endLocation: Int,
        level: Int,
        timeOffsets: (file: Range<Int>, array: Range<Int>),
        into out: inout [Float],
        nTime: Int
    ) async throws {
        let key = SlabKey(
            seriesSlotId: preparedDir.slotId,
            timeChunk: timeChunk,
            segmentStart: segmentStart,
            fileLower: timeOffsets.file.lowerBound,
            fileUpper: timeOffsets.file.upperBound
        )
        let nFileTime = timeOffsets.file.count

        if let segment = activeSlabs[key] {
            let source = (position - segmentStart) * nFileTime
            for i in 0..<nFileTime {
                out[timeOffsets.array.lowerBound + i] = segment[source + i]
            }
            return
        }

        // If earlier locations bound to this segment satisfied the variable from a higher-priority
        // domain and this is already the final bound location, skip wide decoding altogether.
        if locationIndex >= endLocation {
            _ = try await preparedDir.withChunk(index: timeChunk) { omFile in
                try await omFile.reader.read3D(
                    into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                    location: position..<position + 1, level: level, timeOffsets: timeOffsets
                )
            }
            return
        }

        let x = position % splitter.nx
        let segmentEnd = min(segmentStart + splitter.chunknLocations, position - x + splitter.nx)
        let decoded = try await preparedDir.withChunk(index: timeChunk) { omFile -> [Float]? in
            guard omFile.reader.getDimensionsCount() == 3 else {
                try await omFile.reader.read3D(
                    into: &out, ny: splitter.ny, nx: splitter.nx, nTime: nTime, nMembers: splitter.nMembers,
                    location: position..<position + 1, level: level, timeOffsets: timeOffsets
                )
                return nil
            }
            var slab = [Float](repeating: .nan, count: (segmentEnd - segmentStart) * nFileTime)
            try await omFile.reader.read3D(
                into: &slab, ny: splitter.ny, nx: splitter.nx, nTime: nFileTime, nMembers: splitter.nMembers,
                location: segmentStart..<segmentEnd, level: level,
                timeOffsets: (timeOffsets.file, 0..<nFileTime)
            )
            return slab
        }
        guard let decoded, let segment = decoded else { return }
        wideSegmentDecodeCount += 1
        insertSlab(key, data: segment, endLocation: endLocation)
        let source = (position - segmentStart) * nFileTime
        for i in 0..<nFileTime {
            out[timeOffsets.array.lowerBound + i] = segment[source + i]
        }
    }
}

/// Lightweight per-location binding of a `PreparedDomain`.
///
/// Holds only the resolved grid point geometry (`position`, `modelElevation`, `targetElevation`,
/// `modelLat`, `modelLon`, `locationIndex`) and delegates all I/O to its owning `PreparedDomain`.
struct BoundDomainReader<Domain: GenericDomain, Variable: GenericVariable>: GenericReaderProtocol {
    typealias MixingVar = Variable

    let prepared: PreparedDomain<Domain, Variable>
    let position: Int
    let modelElevation: ElevationOrSea
    let targetElevation: Float
    let modelLat: Float
    let modelLon: Float
    let locationIndex: Int

    var domain: Domain { prepared.domain }
    var modelDtSeconds: Int { prepared.domain.dtSeconds }

    func releaseCache() {
        prepared.finishLocation(locationIndex)
    }

    func prefetchData(variable: Variable, time: TimerangeDtAndSettings) async throws {
        guard variable.supportsTimeRange(time.time) else { return }
        if time.dtSeconds == domain.dtSeconds {
            try await prepared.prefetch(variable: variable, position: position, level: time.ensembleMemberLevel, time: time)
            return
        }
        let interpolationType = variable.interpolation
        let timeRead = time.dtSeconds > domain.dtSeconds
            ? time.time.forAggregationTo(modelDt: domain.dtSeconds, interpolation: interpolationType)
            : time.time.forInterpolationTo(modelDt: domain.dtSeconds, interpolation: interpolationType)
        try await prepared.prefetch(
            variable: variable,
            position: position,
            level: time.ensembleMemberLevel,
            time: time.with(time: timeRead)
        )
    }

    private func scaledAbsentUnit(_ unit: SiUnit) -> SiUnit {
        unit == .pascal ? .hectopascal : unit
    }

    private func scale(data: consuming [Float], isElevationCorrectable: Bool, unit: SiUnit) -> DataAndUnit {
        if unit == .pascal {
            return DataAndUnit(data.map { $0 / 100 }, .hectopascal)
        }
        if isElevationCorrectable && unit == .celsius && !modelElevation.numeric.isNaN && !targetElevation.isNaN && targetElevation != modelElevation.numeric {
            let correction = (modelElevation.numeric - targetElevation) * 0.0065
            for i in data.indices {
                data[i] += correction
            }
        }
        return DataAndUnit(data, unit)
    }

    func get(variable: Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        guard variable.supportsTimeRange(time.time) else {
            return DataAndUnit(prepared.sharedNaNBuffer(count: time.time.count), variable.unit)
        }
        if time.dtSeconds == domain.dtSeconds {
            guard let data = try await prepared.readIfPresent(
                variable: variable,
                position: position,
                locationIndex: locationIndex,
                level: time.ensembleMemberLevel,
                time: time
            ) else {
                return DataAndUnit(prepared.sharedNaNBuffer(count: time.time.count), scaledAbsentUnit(variable.unit))
            }
            return scale(data: data, isElevationCorrectable: variable.isElevationCorrectable, unit: variable.unit)
        }

        let interpolationType = variable.interpolation
        if time.dtSeconds > domain.dtSeconds {
            let timeRead = time.time.forAggregationTo(modelDt: domain.dtSeconds, interpolation: interpolationType)
            guard let data = try await prepared.readIfPresent(
                variable: variable,
                position: position,
                locationIndex: locationIndex,
                level: time.ensembleMemberLevel,
                time: time.with(time: timeRead)
            ) else {
                return DataAndUnit(prepared.sharedNaNBuffer(count: time.time.count), scaledAbsentUnit(variable.unit))
            }
            let aggregated = data.aggregate(type: interpolationType, timeOld: timeRead, timeNew: time.time)
            return scale(data: aggregated, isElevationCorrectable: variable.isElevationCorrectable, unit: variable.unit)
        }

        let timeLow = time.time.forInterpolationTo(modelDt: domain.dtSeconds, interpolation: interpolationType)
        guard let data = try await prepared.readIfPresent(
            variable: variable,
            position: position,
            locationIndex: locationIndex,
            level: time.ensembleMemberLevel,
            time: time.with(time: timeLow)
        ) else {
            return DataAndUnit(prepared.sharedNaNBuffer(count: time.time.count), scaledAbsentUnit(variable.unit))
        }
        let interpolated = data.interpolate(
            type: interpolationType,
            timeOld: timeLow,
            timeNew: time.time,
            latitude: modelLat,
            longitude: modelLon,
            scalefactor: variable.scalefactor
        )
        return scale(data: interpolated, isElevationCorrectable: variable.isElevationCorrectable, unit: variable.unit)
    }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        guard let file = await prepared.getStaticFile(type: type) else {
            return nil
        }
        return try await domain.grid.readFromStaticFile(gridpoint: position, file: file)
    }
}

/// Per-location raw-variable read memoizer wrapping `BoundDomainReader`, releasing both its per-location
/// memo table and any expiring spatial segments when the writer finishes streaming the location.
final class BoundCachedDomainReader<Domain: GenericDomain, Variable: GenericVariable>: GenericReaderProtocol where Variable: Hashable {
    typealias MixingVar = Variable

    private struct VariableAndTime: Hashable {
        let variable: Variable
        let time: TimerangeDtAndSettings
    }

    private var cache = [VariableAndTime: DataAndUnit]()
    let reader: BoundDomainReader<Domain, Variable>

    init(reader: BoundDomainReader<Domain, Variable>) {
        self.reader = reader
    }

    var domain: Domain { reader.domain }
    var modelElevation: ElevationOrSea { reader.modelElevation }
    var targetElevation: Float { reader.targetElevation }
    var modelLat: Float { reader.modelLat }
    var modelLon: Float { reader.modelLon }
    var modelDtSeconds: Int { reader.modelDtSeconds }

    func get(variable: Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let key = VariableAndTime(variable: variable, time: time)
        if cache.isEmpty {
            cache.reserveCapacity(GenericReaderCached<Domain, Variable>.initialCapacity)
        } else if let value = cache[key] {
            return value
        }
        let data = try await reader.get(variable: variable, time: time)
        cache[key] = data
        return data
    }

    func releaseCache() {
        cache.removeAll()
        reader.releaseCache()
    }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        try await reader.getStatic(type: type)
    }

    func prefetchData(variable: Variable, time: TimerangeDtAndSettings) async throws {
        try await reader.prefetchData(variable: variable, time: time)
    }
}
