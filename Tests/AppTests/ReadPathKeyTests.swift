import Foundation
import OmFileFormat
import Testing
@testable import App

@Suite struct ReadPathKeyTests {
    @Test func stringEnumsHashByCaseIndex() {
        // Exercise the Hashable witness used by dictionaries, including a non-CaseIterable enum.
        func hash<T: Hashable>(_ value: T) -> Int {
            var hasher = Hasher()
            value.hash(into: &hasher)
            return hasher.finalize()
        }
        #expect(hash(ProbabilityVariable.precipitation_probability) == hash(UInt8(0)))
        #expect(hash(GfsSurfaceField.temperature_100m) == hash(UInt8(2)))
        #expect(hash(ForecastSurfaceVariable.cloud_cover_mid_p75) == hash(UInt16(256)))
        #expect((1...2).contains(MemoryLayout<DomainRegistry>.size))
        for (index, domain) in DomainRegistry.allCases.enumerated() {
            let expected = MemoryLayout<DomainRegistry>.size == 1 ? hash(UInt8(index)) : hash(UInt16(index))
            #expect(hash(domain) == expected)
            #expect(DomainRegistry(rawValue: domain.rawValue) == domain)
        }
        #expect(DomainRegistry.dwd_icon != DomainRegistry.dwd_icon_eu)
        #expect(Set(DomainRegistry.allCases).count == DomainRegistry.allCases.count)
    }

    @Test func seasonalVariablesWithSameCaseIndexStayDistinct() {
        let surface = EcmwfSeasVariableAny(variable: EcmwfSeasVariableSingleLevel.temperature_2m)
        let upper = EcmwfSeasVariableAny(variable: EcmwfSeasVariableUpperLevel.temperature_1000hPa)
        #expect(surface != upper)
        #expect(Set([surface, upper, surface]).count == 2)
    }

    @Test func hourlyRangesMatchExpectedHashInputs() {
        let start = Timestamp(2026, 12, 16)
        let cases: [(hour: Int, duration: Int, expected: UInt)] = [
            // The first two ranges collided with the original multiplier of 31.
            (0, 48, 0x8b9c_1f41_ea08_d430),
            (31, 16, 0x9f7c_5eb3_e299_a0d0),
            (0, 1, 0x31c7_c52e_8c4e_5c80),
            (1, 1, 0x1de7_85bc_93bf_51e0),
            (0, 24, 0x68a2_11f1_3773_24b0),
            (24, 24, 0x8b9c_1f41_ea0a_25b0),
            (0, 168, 0x3a7e_61d5_66f5_41b0),
            (12, 72, 0xc013_333a_f5ea_0430),
            (120, 48, 0x3a7e_61d5_66fb_d930),
            (167, 168, 0x4334_fe7c_41a5_5350)
        ]
        for (hour, duration, expected) in cases {
            let range = TimerangeDt(start: start.add(hour * 3600), nTime: duration, dtSeconds: 3600)
            #expect(UInt(bitPattern: range.toSettings().hashInput) == expected)
        }
    }

    @Test func timerangeSettingsKeysStayDistinct() {
        let start = Timestamp(2026, 12, 16)
        var keys = [TimerangeDtAndSettings]()
        for nTime in [24, 48] {
            for dt in [900, 3600] {
                for member in 0..<3 {
                    for level in 0..<2 {
                        for previousDay in 0..<3 {
                            keys.append(TimerangeDtAndSettings(time: TimerangeDt(start: start, nTime: nTime, dtSeconds: dt), ensembleMember: member, ensembleMemberLevel: level, previousDay: previousDay))
                        }
                    }
                }
            }
        }
        var table = [TimerangeDtAndSettings: Int]()
        for (i, key) in keys.enumerated() {
            table[key] = i
        }
        #expect(table.count == keys.count)
        for (i, key) in keys.enumerated() {
            #expect(table[key] == i)
            // A rebuilt key is equal and hashes equally
            let copy = TimerangeDtAndSettings(time: key.time, ensembleMember: key.ensembleMember, ensembleMemberLevel: key.ensembleMemberLevel, previousDay: key.previousDay)
            #expect(copy == key)
            #expect(copy.hashValue == key.hashValue)
        }
    }

    @Test func levelVariablesCompareAndHashStoredFields() {
        func hash<T: Hashable>(_ value: T) -> Int {
            var hasher = Hasher()
            value.hash(into: &hasher)
            return hasher.finalize()
        }
        func fieldHash<T: Hashable>(_ variable: T, _ level: Int) -> Int {
            var hasher = Hasher()
            hasher.combine(variable)
            hasher.combine(level)
            return hasher.finalize()
        }
        let pressure = IconPressureVariable(variable: .temperature, level: 850)
        #expect(pressure == IconPressureVariable(rawValue: "temperature_850hPa"))
        #expect(pressure != IconPressureVariable(variable: .temperature, level: 800))
        #expect(pressure != IconPressureVariable(variable: .relative_humidity, level: 850))
        // Hashing the fields instead of the formatted `rawValue` proves that the field-based witness is used
        #expect(hash(pressure) == fieldHash(IconPressureVariableType.temperature, 850))

        let height = UkmoHeightVariable(variable: .wind_speed, level: 100)
        #expect(height == UkmoHeightVariable(rawValue: "wind_speed_100m"))
        #expect(height != UkmoHeightVariable(variable: .wind_speed, level: 200))
        #expect(hash(height) == fieldHash(UkmoHeightVariableType.wind_speed, 100))
        #expect(Set([pressure, IconPressureVariable(variable: .temperature, level: 850)]).count == 1)
    }

    /// HRRR corrects wind for true north. Pressure, radiation and snow depend on coordinates or elevation.
    @Test(arguments: ["wind_direction_10m", "surface_pressure", "direct_radiation", "rain", "temperature_850hPa"])
    func sharedMappingsUseTheLocationOfEachReader(name: String) async throws {
        struct LocationReader: GenericReaderProtocol {
            let modelLat: Float
            let modelLon: Float
            let modelElevation: ElevationOrSea
            let targetElevation: Float
            let modelDtSeconds = 3600

            func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
            func prefetchData(variable: HrrrVariable, time: TimerangeDtAndSettings) async throws {}
            func get(variable: HrrrVariable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
                return DataAndUnit([300, 500], .celsius)
            }
        }
        let readers = [
            LocationReader(modelLat: 40, modelLon: -110, modelElevation: .elevation(1500), targetElevation: 1500),
            LocationReader(modelLat: 45, modelLon: -80, modelElevation: .elevation(200), targetElevation: 220),
            LocationReader(modelLat: 45, modelLon: -80, modelElevation: .elevation(200), targetElevation: 900)
        ]
        let variable = try #require(ForecastVariable(rawValue: name))
        let time = TimerangeDt(start: Timestamp(2026, 6, 26, 18), nTime: 2, dtSeconds: 3600).toSettings()
        var options = try GenericReaderOptions()
        options.shared = SharedReaderState()
        for reader in readers {
            let separate = VariableHourlyDeriver(reader: reader, options: try GenericReaderOptions(), domainRegistry: .ncep_hrrr_conus)
            let shared = VariableHourlyDeriver(reader: reader, options: options, domainRegistry: .ncep_hrrr_conus)
            let expected = try #require(await separate.get(variable: variable, time: time))
            let result = try #require(await shared.get(variable: variable, time: time))
            #expect(result.data == expected.data)
        }
    }

    @Test func decodedChunksMatchDirectReads() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).om").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        // The last chunk of each row only holds 2 of 4 cells
        let (ny, nx, nt) = (3, 10, 12)
        let values = (0..<ny * nx * nt).map { $0 % 17 == 0 ? Float.nan : Float($0) }
        let handle = try FileHandle.createNewFile(file: path)
        let writer = OmFileWriter(fn: handle, initialCapacity: 1024)
        let array = try writer.prepareArray(type: Float.self, dimensions: [3, 10, 12], chunkDimensions: [1, 4, 12], compression: .pfor_delta2d_int16, scale_factor: 10, add_offset: 0)
        try array.writeData(array: values)
        let variable = try writer.write(array: array.finalise(), name: "data", children: [])
        try writer.writeTrailer(rootVariable: variable)

        let reader = try await OmFileReader(mmapFile: path).expectArray(of: Float.self)
        let directory = OmFileSystemManager.SeriesDirectory(local: nil, remote: nil)
        let decoded = DecodedChunks()
        for location in [0, 3, 4, 9, 8, 13, 29, 0] {
            for offsets in [(file: 2..<9, array: 1..<8), (file: 0..<12, array: 0..<12)] {
                var expected = [Float](repeating: -1, count: 12)
                var result = expected
                try await reader.read3D(into: &expected, ny: ny, nx: nx, nTime: 12, nMembers: 1, location: location..<location + 1, level: 0, timeOffsets: offsets)
                try await reader.read3D(into: &result, ny: ny, nx: nx, nTime: 12, nMembers: 1, location: location..<location + 1, level: 0, timeOffsets: offsets, decoded: (decoded, directory, 0))
                #expect(result.map(\.bitPattern) == expected.map(\.bitPattern))
            }
        }
    }
}
