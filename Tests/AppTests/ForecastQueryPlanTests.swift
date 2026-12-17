import Foundation
import Testing
import OmFileFormat
import OmTime
@testable import App

@Suite(.serialized) struct ForecastQueryPlanTests {
    @Test func preparedDomainResolvesOnceAndReleasesSharedSlabsDeterministically() async throws {
        try FileManager.default.createDirectory(atPath: OpenMeteo.dataDirectory, withIntermediateDirectories: true)
        let fixture = try await PlanSplitterFixture.write()
        defer { fixture.remove() }

        let options = try GenericReaderOptions()
        let context = RequestPlanContext()

        // 1. Single-location plan: 0 wide-segment decodes, 0 retained slab bytes
        let singlePrepared = try await PreparedDomain<PlanTestDomain, PlanTestVariable>(
            domain: fixture.domain,
            options: options,
            context: context
        )
        let singleBound = try await singlePrepared.bind(position: 2, locationIndex: 0)
        let readTime = fixture.time.toSettings()
        let singleResult = try await singleBound.get(variable: fixture.variable, time: readTime)
        #expect(singleResult.data == fixture.expected(location: 2, time: fixture.time))
        #expect(singlePrepared.wideSegmentDecodeCount == 0)
        #expect(singlePrepared.activeSlabBytes == 0)

        // 2. Multi-location plan: locations 1, 3, 5 share spatial chunk [0..<6], location 14 is alone in [12..<15]
        let multiPrepared = try await PreparedDomain<PlanTestDomain, PlanTestVariable>(
            domain: fixture.domain,
            options: options,
            context: RequestPlanContext()
        )
        let positions = [1, 3, 5, 14]
        let boundReaders = try await positions.enumerated().asyncMap { index, pos in
            BoundCachedDomainReader(reader: try await multiPrepared.bind(position: pos, locationIndex: index))
        }

        // Location 0 (pos 1): decodes shared spatial chunk [0..<6] across 2 time chunks -> 2 wide decodes
        let r0 = try await boundReaders[0].get(variable: fixture.variable, time: readTime)
        #expect(r0.data == fixture.expected(location: 1, time: fixture.time))
        #expect(multiPrepared.resolvedSeriesCount == 1)
        #expect(multiPrepared.wideSegmentDecodeCount == 2)
        #expect(multiPrepared.activeSlabBytes > 0)
        boundReaders[0].releaseCache()
        // Locations 1 and 2 still need the slab, so it remains live
        #expect(multiPrepared.activeSlabBytes > 0)

        // Location 1 (pos 3): served from live slab without new decodes
        let r1 = try await boundReaders[1].get(variable: fixture.variable, time: readTime)
        #expect(r1.data == fixture.expected(location: 3, time: fixture.time))
        #expect(multiPrepared.wideSegmentDecodeCount == 2)
        boundReaders[1].releaseCache()
        #expect(multiPrepared.activeSlabBytes > 0)

        // Location 2 (pos 5): final reader of chunk [0..<6]; slab is freed deterministically on releaseCache()
        let r2 = try await boundReaders[2].get(variable: fixture.variable, time: readTime)
        #expect(r2.data == fixture.expected(location: 5, time: fixture.time))
        #expect(multiPrepared.wideSegmentDecodeCount == 2)
        boundReaders[2].releaseCache()
        #expect(multiPrepared.activeSlabBytes == 0)

        // Location 3 (pos 14): unshared spatial chunk [12..<15] reads 1 cell directly (0 extra wide decodes)
        let r3 = try await boundReaders[3].get(variable: fixture.variable, time: readTime)
        #expect(r3.data == fixture.expected(location: 14, time: fixture.time))
        #expect(multiPrepared.wideSegmentDecodeCount == 2)
        boundReaders[3].releaseCache()
        #expect(multiPrepared.activeSlabBytes == 0)

        // Absent variable returns scaled unit (.pascal -> .hectopascal) and resolves series only once
        let absentPressure = PlanTestVariable(file: "__plan_absent_\(UUID().uuidString)", unit: .pascal)
        let a0 = try await boundReaders[0].get(variable: absentPressure, time: readTime)
        let a1 = try await boundReaders[1].get(variable: absentPressure, time: readTime)
        #expect(a0.unit == .hectopascal)
        #expect(a0.data.count == fixture.time.count && a0.data.allSatisfy(\.isNaN))
        #expect(a1.unit == .hectopascal)
        #expect(multiPrepared.resolvedSeriesCount == 2)
    }

    @Test(arguments: [DomainRegistry.ncep_gfs013, .ncep_hrrr_conus, .meteofrance_arome_france_hd, .kma_gdps])
    func sharedHourlyDeriverPlanMatchesStandalonePerLocationDerivers(domain: DomainRegistry) async throws {
        let options = try GenericReaderOptions(tilt: 32, azimuth: -25)
        let sharedPlan = HourlyDeriverPlan<SyntheticWeatherReader>(options: options, domainRegistry: domain)
        let time = TimerangeDt(start: Timestamp(2026, 6, 21, 6), nTime: 12, dtSeconds: 3600).toSettings()

        let locations: [(lat: Float, lon: Float, modelElev: Float, targetElev: Float)] = [
            (48.85, 2.35, 45, 50),      // small elevation delta
            (47.26, 11.39, 1400, 580),  // >100 m elevation delta (triggers snow/rain cutoff)
            (39.74, -104.99, 1600, 1620),
            (35.68, 139.69, 30, 850)    // >100 m elevation delta
        ]
        let variables: [ForecastVariable] = [
            .surface(.init(.temperature_2m, 0)),
            .surface(.init(.apparent_temperature, 0)),
            .surface(.init(.wind_speed_10m, 0)),
            .surface(.init(.wind_direction_10m, 0)),
            .surface(.init(.diffuse_radiation, 0)),
            .surface(.init(.direct_radiation, 0)),
            .surface(.init(.direct_normal_irradiance, 0)),
            .surface(.init(.global_tilted_irradiance, 0)),
            .surface(.init(.et0_fao_evapotranspiration, 0)),
            .surface(.init(.surface_pressure, 0)),
            .surface(.init(.rain, 0)),
            .surface(.init(.snowfall_water_equivalent, 0)),
            .pressure(.init(variable: ForecastPressureVariable(variable: .wind_direction, level: 850), isSpread: false))
        ]

        for loc in locations {
            let rawA = SyntheticWeatherReader(
                modelLat: loc.lat,
                modelLon: loc.lon,
                modelElevation: .elevation(loc.modelElev),
                targetElevation: loc.targetElev
            )
            let rawB = SyntheticWeatherReader(
                modelLat: loc.lat,
                modelLon: loc.lon,
                modelElevation: .elevation(loc.modelElev),
                targetElevation: loc.targetElev
            )
            let sharedDeriver = VariableHourlyDeriver(reader: rawA, plan: sharedPlan)
            let standaloneDeriver = VariableHourlyDeriver(reader: rawB, options: options, domainRegistry: domain)

            for variable in variables {
                let sharedOut = try await sharedDeriver.get(variable: variable, time: time)
                let standaloneOut = try await standaloneDeriver.get(variable: variable, time: time)
                #expect(sharedOut?.unit == standaloneOut?.unit)
                #expect(bitsEqual(sharedOut?.data, standaloneOut?.data))
            }
        }
        // Each variable is compiled at most once for standard and once for >100 m elevation correction
        #expect(sharedPlan.compiledMappingCount <= variables.count * 2)
    }

    @Test func supplementalReaderMixerMatchesNameBasedMixer() async throws {
        let time = TimerangeDt(start: Timestamp(2026, 6, 1, 0), nTime: 6, dtSeconds: 3600).toSettings()
        let p2m = try #require(Gfs013Variable(rawValue: "temperature_2m"))
        let sCape = try #require(Gfs025Variable(rawValue: "cape"))
        let s850 = try #require(Gfs025Variable(rawValue: "temperature_850hPa"))
        let primary = SyntheticGfs013Reader(values: [
            p2m: [10, 11, 12, 13, 14, 15]
        ])
        let supplemental = SyntheticGfs025Reader(values: [
            sCape: [100, 200, 300, 400, 500, 600],
            s850: [1, 2, 3, 4, 5, 6]
        ])

        let typedMixer = SupplementalReaderMixer(
            primary: primary,
            supplemental: supplemental,
            variableMap: SupplementalVariableMap()
        )
        let legacyMixer = GenericReaderMixerByVariableName<VariableSchemaUnion<Gfs013Variable, Gfs025Variable>>(
            reader: [supplemental, primary]
        )

        for name in ["temperature_2m", "cape", "temperature_850hPa"] {
            let v = try #require(VariableSchemaUnion<Gfs013Variable, Gfs025Variable>(rawValue: name))
            let typed = try await typedMixer.get(variable: v, time: time)
            let legacy = try await legacyMixer.get(variable: v, time: time)
            #expect(typed.unit == legacy.unit)
            #expect(bitsEqual(typed.data, legacy.data))
        }

        // Also verify gap-filling when primary and supplemental share an overlapping variable name
        let sharedVar = PlanTestVariable(file: "temperature_2m")
        let overlapPrimary = SyntheticPlanVarReader(values: [sharedVar: [10, 11, .nan, .nan, .nan, .nan]])
        let overlapSupplemental = SyntheticPlanVarReader(values: [sharedVar: [9, 10, 12, 13, 14, 15]])
        let overlapTyped = SupplementalReaderMixer(
            primary: overlapPrimary,
            supplemental: overlapSupplemental,
            variableMap: SupplementalVariableMap()
        )
        let overlapLegacy = GenericReaderMixerByVariableName<VariableSchemaUnion<PlanTestVariable, PlanTestVariable>>(
            reader: [overlapSupplemental, overlapPrimary]
        )
        let overlapUnion = try #require(VariableSchemaUnion<PlanTestVariable, PlanTestVariable>(rawValue: "temperature_2m"))
        let oTyped = try await overlapTyped.get(variable: overlapUnion, time: time)
        let oLegacy = try await overlapLegacy.get(variable: overlapUnion, time: time)
        #expect(oTyped.unit == oLegacy.unit)
        #expect(bitsEqual(oTyped.data, oLegacy.data))
    }

    @Test func bestMatchAndSeamlessPlansBindAcrossGlobalRegions() async throws {
        try FileManager.default.createDirectory(atPath: OpenMeteo.dataDirectory, withIntermediateDirectories: true)
        let options = try GenericReaderOptions()
        let context = RequestPlanContext()
        let bestMatchPlan = try await MultiDomains.best_match.preparePlan(
            options: options,
            biasCorrection: true,
            include15Min: true,
            context: context
        )
        let gfsSeamlessPlan = try await MultiDomains.gfs_seamless.preparePlan(
            options: options,
            biasCorrection: true,
            include15Min: true,
            context: context
        )

        // Span Benelux, Scandinavia, UK, Central Europe, Western Europe, North America, Japan, Rest of World
        let coords: [(Float, Float)] = [
            (52.37, 4.89),    // Amsterdam (Benelux)
            (59.91, 10.75),   // Oslo (Scandinavia)
            (51.51, -0.13),   // London (UK)
            (52.52, 13.41),   // Berlin (Central Europe)
            (48.85, 2.35),    // Paris (Western Europe)
            (40.71, -74.01),  // New York (North America)
            (35.68, 139.69),  // Tokyo (Japan)
            (-33.87, 151.21)  // Sydney (Rest of World)
        ]

        let time = TimerangeDt(start: Timestamp(2026, 6, 21, 0), nTime: 6, dtSeconds: 3600).toSettings()
        for (idx, (lat, lon)) in coords.enumerated() {
            let bmBound = try #require(try await bestMatchPlan.bind(lat: lat, lon: lon, elevation: 50, mode: .land, locationIndex: idx))
            let bmStandalone = try #require(try await MultiDomains.best_match.getReaders(lat: lat, lon: lon, elevation: 50, mode: .land, options: options, biasCorrection: true, include15Min: true))
            #expect(bmBound.hourly?.modelLat == bmStandalone.hourly?.modelLat)
            #expect(bmBound.hourly?.modelLon == bmStandalone.hourly?.modelLon)

            let radA = try await bmBound.hourly?.get(variable: .surface(.init(.terrestrial_radiation, 0)), time: time)
            let radB = try await bmStandalone.hourly?.get(variable: .surface(.init(.terrestrial_radiation, 0)), time: time)
            #expect(bitsEqual(radA?.data, radB?.data))

            let gfsBound = try #require(try await gfsSeamlessPlan.bind(lat: lat, lon: lon, elevation: 50, mode: .land, locationIndex: idx))
            #expect(gfsBound.hourly?.modelLat.isFinite == true)
            bmBound.hourly?.releaseCache()
            gfsBound.hourly?.releaseCache()
        }
    }

    private func bitsEqual(_ lhs: [Float]?, _ rhs: [Float]?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case (let a?, let b?) where a.count == b.count:
            return zip(a, b).allSatisfy { $0.bitPattern == $1.bitPattern || ($0.isNaN && $1.isNaN) }
        default:
            return false
        }
    }
}

// MARK: - Test Fixtures

private struct PlanTestDomain: GenericDomain {
    var grid: any Gridable { RegularGrid(nx: 15, ny: 3, latMin: 0, lonMin: 0, dx: 0.1, dy: 0.1) }
    var domainRegistry: DomainRegistry { .ecmwf_ifs01_ensemble }
    var domainRegistryStatic: DomainRegistry? { nil }
    var countEnsembleMember: Int { 1 }
    var dtSeconds: Int { 3600 }
    var updateIntervalSeconds: Int { 3600 }
    var masterTimeRange: Range<Timestamp>? { nil }
    /// Gives chunknLocations = 6 locations per spatial chunk
    var omFileLength: Int { 512 }
}

private struct PlanTestVariable: GenericVariable, Hashable {
    let file: String
    var unit: SiUnit = .celsius
    var interpolation: ReaderInterpolation { .linear }

    init(file: String, unit: SiUnit = .celsius) {
        self.file = file
        self.unit = unit
    }

    init?(rawValue: String) { self.file = rawValue }
    var rawValue: String { file }
    var omFileName: (file: String, level: Int) { (file, 0) }
    var scalefactor: Float { 1 }
    var isElevationCorrectable: Bool { false }
    var storePreviousForecast: Bool { false }
}

private struct PlanSplitterFixture {
    let domain: PlanTestDomain
    let variable: PlanTestVariable
    let time: TimerangeDt

    static func write() async throws -> Self {
        let domain = PlanTestDomain()
        let splitter = OmFileSplitter(domain)
        let hour = Timestamp(2026, 11, 17).timeIntervalSince1970 / 3600
        let chunkBorder = Timestamp((hour / domain.omFileLength + 1) * domain.omFileLength * 3600)
        let time = TimerangeDt(start: chunkBorder.add(hours: -4), nTime: 8, dtSeconds: 3600)
        let variable = PlanTestVariable(file: "__plan_read_\(UUID().uuidString)")
        let nx = domain.grid.nx
        try await splitter.updateFromTimeOrientedStreaming3D(
            variable: variable.omFileName.file,
            run: time.range.lowerBound,
            time: time,
            scalefactor: 1,
            onlyGeneratePreviousDays: false
        ) { y, x, _ in
            var data = [Float]()
            for row in y {
                for col in x {
                    for t in 0..<time.count {
                        data.append(Float((Int(row) * nx + Int(col)) * 100 + t))
                    }
                }
            }
            return ArraySlice(data)
        }
        await OmFileSystemManager.instance.localFileSystem.updateRecursivelyIfRequired(now: .now().add(hours: 1))
        for _ in 0..<20 {
            if let dir = try await OmFileSystemManager.instance.getSeriesDirectory(
                domain: domain.domainRegistry,
                variable: variable.omFileName.file,
                ensembleMember: 0,
                previousDay: 0
            ), dir.chunkRange.count == 2 {
                return .init(domain: domain, variable: variable, time: time)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        let fixture = Self(domain: domain, variable: variable, time: time)
        fixture.remove()
        Issue.record("Fixture chunks did not appear in OmFileSystemManager")
        throw CancellationError()
    }

    func expected(location: Int, time read: TimerangeDt) -> [Float] {
        read.map { t in
            guard let idx = time.index(of: t) else { return .nan }
            return Float(location * 100 + idx)
        }
    }

    func remove() {
        let path = OmFileType.domainChunk(
            domain: domain.domainRegistry,
            variable: variable.omFileName.file,
            type: .chunk,
            chunk: 0,
            ensembleMember: 0,
            previousDay: 0
        ).getFilePath()
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())
    }
}

private struct SyntheticWeatherReader: GenericReaderProtocol {
    typealias MixingVar = ForecastVariable

    let modelLat: Float
    let modelLon: Float
    let modelElevation: ElevationOrSea
    let targetElevation: Float
    var modelDtSeconds: Int { 3600 }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
    func prefetchData(variable: ForecastVariable, time: TimerangeDtAndSettings) async throws {}

    func get(variable: ForecastVariable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let n = time.time.count
        let seed = Float(abs(variable.rawValue.utf8.reduce(0) { ($0 &* 31) &+ Int($1) } % 20))
        let unit: SiUnit
        switch variable.rawValue {
        case "temperature_2m", "dew_point_2m", "temperature_850hPa":
            unit = .celsius
        case "relative_humidity_2m", "cloud_cover":
            unit = .percentage
        case "shortwave_radiation":
            unit = .wattPerSquareMetre
        case "precipitation", "rain", "snowfall_water_equivalent":
            unit = .millimetre
        case "pressure_msl":
            unit = .hectopascal
        default:
            unit = .metrePerSecond
        }
        let values = (0..<n).map { i -> Float in
            switch unit {
            case .wattPerSquareMetre:
                return Float((i % 12) * 45) + seed
            case .hectopascal:
                return 1013.25 + Float(i) * 0.2
            case .percentage:
                return min(95, 45 + Float(i * 3))
            case .celsius:
                return ( Float(i) - 4.0 ) * 1.5 + seed * 0.1
            default:
                return Float(i + 1) * 0.8 + seed * 0.05
            }
        }
        return DataAndUnit(values, unit)
    }
}

private struct SyntheticGfs013Reader: GenericReaderProtocol {
    typealias MixingVar = Gfs013Variable
    let values: [Gfs013Variable: [Float]]

    var modelLat: Float { 48.8 }
    var modelLon: Float { 2.3 }
    var modelElevation: ElevationOrSea { .elevation(50) }
    var targetElevation: Float { 50 }
    var modelDtSeconds: Int { 3600 }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
    func prefetchData(variable: Gfs013Variable, time: TimerangeDtAndSettings) async throws {}

    func get(variable: Gfs013Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let data = values[variable] ?? [Float](repeating: .nan, count: time.time.count)
        return DataAndUnit(data, variable.unit)
    }
}

private struct SyntheticGfs025Reader: GenericReaderProtocol {
    typealias MixingVar = Gfs025Variable
    let values: [Gfs025Variable: [Float]]

    var modelLat: Float { 48.75 }
    var modelLon: Float { 2.25 }
    var modelElevation: ElevationOrSea { .elevation(55) }
    var targetElevation: Float { 50 }
    var modelDtSeconds: Int { 3600 }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
    func prefetchData(variable: Gfs025Variable, time: TimerangeDtAndSettings) async throws {}

    func get(variable: Gfs025Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let data = values[variable] ?? [Float](repeating: .nan, count: time.time.count)
        return DataAndUnit(data, variable.unit)
    }
}

private struct SyntheticPlanVarReader: GenericReaderProtocol {
    typealias MixingVar = PlanTestVariable
    let values: [PlanTestVariable: [Float]]

    var modelLat: Float { 48.8 }
    var modelLon: Float { 2.3 }
    var modelElevation: ElevationOrSea { .elevation(50) }
    var targetElevation: Float { 50 }
    var modelDtSeconds: Int { 3600 }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
    func prefetchData(variable: PlanTestVariable, time: TimerangeDtAndSettings) async throws {}

    func get(variable: PlanTestVariable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let data = values[variable] ?? [Float](repeating: .nan, count: time.time.count)
        return DataAndUnit(data, variable.unit)
    }
}
