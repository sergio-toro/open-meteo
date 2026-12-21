import Foundation
import Testing
@testable import App

@Suite struct GridCellSeriesPoolTests {
    private let domain = SplitterTestDomain()

    private struct PoolTestVariable: GenericVariable {
        let file: String
        var unit: SiUnit
        var interpolation: ReaderInterpolation = .linear
        var isElevationCorrectable: Bool

        init(file: String, unit: SiUnit = .celsius, isElevationCorrectable: Bool = false) {
            self.file = file
            self.unit = unit
            self.isElevationCorrectable = isElevationCorrectable
        }

        init?(rawValue: String) {
            self.file = rawValue
            self.unit = .celsius
            self.isElevationCorrectable = false
        }

        var rawValue: String { file }
        var omFileName: (file: String, level: Int) { (file, 0) }
        var scalefactor: Float { 1 }
        var storePreviousForecast: Bool { false }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.file == rhs.file }
        func hash(into hasher: inout Hasher) { hasher.combine(file) }
    }

    private struct MockOptionalReader: GenericReaderOptionalProtocol {
        typealias VariableOpt = PoolTestVariable
        let modelLat: Float = 42
        let modelLon: Float = 1
        let modelElevation: ElevationOrSea = .noData
        let targetElevation: Float = .nan
        let modelDtSeconds: Int = 3600
        let responses: [String: DataAndUnit?]
        let hasStoredData: Bool

        init(responses: [String: DataAndUnit?], hasStoredData: Bool = true) {
            self.responses = responses
            self.hasStoredData = hasStoredData
        }

        func get(variable: PoolTestVariable, time: TimerangeDtAndSettings) async throws -> DataAndUnit? {
            responses[variable.file] ?? nil
        }

        func prefetchData(variable: PoolTestVariable, time: TimerangeDtAndSettings) async throws -> Bool {
            responses[variable.file] != nil
        }

        func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
    }

    @Test func poolIsolatesRunsAndCoordinates() {
        let pool = GridCellSeriesPool()
        typealias SeriesKey = GenericReaderCached<SplitterTestDomain, SplitterTestVariable>.VariableAndTime
        let base = GridCellSeriesPool.Key(
            reader: ObjectIdentifier(GenericReaderCached<SplitterTestDomain, SplitterTestVariable>.self),
            domain: .ecmwf_ifs01_ensemble,
            position: 4,
            latitude: Float(42.0).bitPattern,
            longitude: Float(1.5).bitPattern,
            run: 20261221000000
        )
        let same = pool.register(base, seriesKey: SeriesKey.self)
        let same2 = pool.register(base, seriesKey: SeriesKey.self)
        #expect(same === same2)
        #expect(same.users == 2)
        #expect(same.everShared)

        let diffRun = GridCellSeriesPool.Key(
            reader: base.reader, domain: base.domain, position: base.position,
            latitude: base.latitude, longitude: base.longitude, run: 20261221060000
        )
        let otherRun = pool.register(diffRun, seriesKey: SeriesKey.self)
        #expect(otherRun !== same)
        #expect(otherRun.users == 1)

        let diffLat = GridCellSeriesPool.Key(
            reader: base.reader, domain: base.domain, position: base.position,
            latitude: Float(42.1).bitPattern, longitude: base.longitude, run: base.run
        )
        let otherLat = pool.register(diffLat, seriesKey: SeriesKey.self)
        #expect(otherLat !== same)
        #expect(pool.count == 3)

        #expect(!same.release())
        #expect(same.everShared)
        #expect(same.release())
        pool.remove(base)
        #expect(otherRun.release())
        pool.remove(diffRun)
        #expect(otherLat.release())
        pool.remove(diffLat)
        #expect(pool.count == 0)
    }

    @Test func readersShareGridCellSeriesAndKeepCellAliveForLastUser() async throws {
        let splitter = OmFileSplitter(domain)
        let hour = Timestamp(2026, 11, 17).timeIntervalSince1970 / 3600
        let chunkBorder = Timestamp((hour / domain.omFileLength + 1) * domain.omFileLength * 3600)
        let timeRange = TimerangeDt(start: chunkBorder.add(hours: -6), nTime: 12, dtSeconds: 3600)
        let variable = PoolTestVariable(file: "__cell_pool_\(UUID().uuidString)", unit: .celsius, isElevationCorrectable: true)
        let nx = domain.grid.nx
        try await splitter.updateFromTimeOrientedStreaming3D(variable: variable.omFileName.file, run: timeRange.range.lowerBound, time: timeRange, scalefactor: 1, onlyGeneratePreviousDays: false) { y, x, _ in
            var data = [Float]()
            for row in y {
                for column in x {
                    for t in 0..<timeRange.count {
                        data.append(Float((Int(row) * nx + Int(column)) * 100 + t))
                    }
                }
            }
            return ArraySlice(data)
        }
        defer {
            let path = OmFileType.domainChunk(domain: domain.domainRegistry, variable: variable.omFileName.file, type: .chunk, chunk: 0, ensembleMember: 0, previousDay: 0).getFilePath()
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())
        }
        var visible = false
        for _ in 0..<30 {
            if let dir = try await OmFileSystemManager.instance.getSeriesDirectory(domain: domain.domainRegistry, variable: variable.omFileName.file, ensembleMember: 0, previousDay: 0), dir.chunkRange.count == 2 {
                visible = true
                break
            }
            try await Task.sleep(for: .seconds(1))
        }
        #expect(visible)

        let pooledOptions = try GenericReaderOptions()
        let pool = try #require(pooledOptions.gridCellPool)
        var unpooledOptions = try GenericReaderOptions()
        unpooledOptions.gridCellPool = nil

        let times = [
            TimerangeDt(start: timeRange.range.lowerBound, nTime: 24, dtSeconds: 900).toSettings(),
            TimerangeDt(start: timeRange.range.lowerBound, nTime: 12, dtSeconds: 3600).toSettings()
        ]
        let first = GenericReaderCached(reader: try await GenericReader<SplitterTestDomain, PoolTestVariable>(domain: domain, position: 4, elevation: 100, options: pooledOptions))
        let second = GenericReaderCached(reader: try await GenericReader<SplitterTestDomain, PoolTestVariable>(domain: domain, position: 4, elevation: 600, options: pooledOptions))
        let other = GenericReaderCached(reader: try await GenericReader<SplitterTestDomain, PoolTestVariable>(domain: domain, position: 5, elevation: .nan, options: pooledOptions))
        let ref1 = GenericReaderCached(reader: try await GenericReader<SplitterTestDomain, PoolTestVariable>(domain: domain, position: 4, elevation: 100, options: unpooledOptions))
        let ref2 = GenericReaderCached(reader: try await GenericReader<SplitterTestDomain, PoolTestVariable>(domain: domain, position: 4, elevation: 600, options: unpooledOptions))

        #expect(pool.count == 2)
        for time in times {
            let r1 = try await first.get(variable: variable, time: time)
            let e1 = try await ref1.get(variable: variable, time: time)
            #expect(r1.data.map(\.bitPattern) == e1.data.map(\.bitPattern))
            #expect(r1.unit == e1.unit)

            let r2 = try await second.get(variable: variable, time: time)
            let e2 = try await ref2.get(variable: variable, time: time)
            #expect(r2.data.map(\.bitPattern) == e2.data.map(\.bitPattern))
            #expect(r2.unit == e2.unit)
        }

        // Release first reader twice; cell must remain tracked for second reader
        first.releaseCache()
        first.releaseCache()
        #expect(pool.count == 2)

        // Second reader still returns exact results after first releases
        let r2After = try await second.get(variable: variable, time: times[1])
        let e2After = try await ref2.get(variable: variable, time: times[1])
        #expect(r2After.data.map(\.bitPattern) == e2After.data.map(\.bitPattern))

        // Releasing all users removes every cell from the pool
        second.releaseCache()
        other.releaseCache()
        #expect(pool.count == 0)
    }

    @Test func sharedNaNArrayIsCopyOnWriteSafe() {
        for count in [0, 1, 112, 384, 500] {
            var arr = SharedNaNArray.get(count: count)
            #expect(arr.count == count)
            #expect(arr.allSatisfy { $0.isNaN })
            if count > 0 {
                arr[0] = 42
                let fresh = SharedNaNArray.get(count: count)
                #expect(fresh[0].isNaN)
            }
        }
    }

    @Test func multiSameTypeFastPathsMatchReference() async throws {
        let v = PoolTestVariable(file: "t", unit: .celsius)
        let time = TimerangeDt(start: Timestamp(2026, 11, 17), nTime: 6, dtSeconds: 3600).toSettings()
        let allNaN: [Float] = [.nan, .nan, .nan, .nan, .nan, .nan]
        let partial: [Float] = [1, 2, 3, .nan, .nan, .nan]
        let full: [Float] = [10, 20, 30, 40, 50, 60]

        // Single reader fast path
        let single = GenericReaderMultiSameType<PoolTestVariable>(
            reader: [MockOptionalReader(responses: ["t": DataAndUnit(full, .celsius)])]
        )
        let singleOut = try #require(try await single.get(variable: v, time: time))
        #expect(singleOut.data.map(\.bitPattern) == full.map(\.bitPattern))

        // Higher-priority all-NaN keeps its unit (.celsius) and adopts lower-priority data
        let low = MockOptionalReader(responses: ["t": DataAndUnit(full, .kelvin)])
        let highNaN = MockOptionalReader(responses: ["t": DataAndUnit(allNaN, .celsius)])
        for smooth in [false, true] {
            let multi = GenericReaderMultiSameType<PoolTestVariable>(reader: [low, highNaN], smoothTransitions: smooth)
            let out = try #require(try await multi.get(variable: v, time: time))
            #expect(out.unit == .celsius)
            #expect(out.data.map(\.bitPattern) == full.map(\.bitPattern))
        }

        // Lower-priority all-NaN leaves higher-priority partial data untouched
        let highPartial = MockOptionalReader(responses: ["t": DataAndUnit(partial, .celsius)])
        let lowNaN = MockOptionalReader(responses: ["t": DataAndUnit(allNaN, .celsius)])
        let untouched = GenericReaderMultiSameType<PoolTestVariable>(reader: [lowNaN, highPartial], smoothTransitions: true)
        let untouchedOut = try #require(try await untouched.get(variable: v, time: time))
        #expect(untouchedOut.data.map(\.bitPattern) == partial.map(\.bitPattern))

        // Partial + full matches DataAndUnit.combined(withLowerPriority:) bit-for-bit
        let mixed = GenericReaderMultiSameType<PoolTestVariable>(reader: [low, highPartial], smoothTransitions: true)
        let mixedOut = try #require(try await mixed.get(variable: v, time: time))
        let expected = DataAndUnit(partial, .celsius).combined(withLowerPriority: DataAndUnit(full, .kelvin))
        #expect(mixedOut.unit == expected.unit)
        #expect(mixedOut.data.map(\.bitPattern) == expected.data.map(\.bitPattern))
    }
}
