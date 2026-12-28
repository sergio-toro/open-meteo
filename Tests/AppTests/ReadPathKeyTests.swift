import Foundation
import Testing
@testable import App

@Suite struct ReadPathKeyTests {
    @Test func domainCaseIndexMatchesDeclarationOrder() {
        #expect(MemoryLayout<DomainRegistry>.size <= 2)
        for (index, domain) in DomainRegistry.allCases.enumerated() {
            #expect(domain.caseIndex == index)
            #expect(DomainRegistry(rawValue: domain.rawValue) == domain)
        }
        #expect(DomainRegistry.dwd_icon != DomainRegistry.dwd_icon_eu)
        #expect(Set(DomainRegistry.allCases).count == DomainRegistry.allCases.count)
    }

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
    @Test func decodedChunkKeysStayDistinct() {
        let cache = DecodedChunkCache()
        var count = 0
        for domain in [DomainRegistry.dwd_icon, .dwd_icon_eu] {
            for variable in ["temperature_2m", "temperature_850hPa"] {
                for member in 0..<2 {
                    for chunk in 10..<12 {
                        for segment in [0, 6, 1 << 20] {
                            for fileTime in [0..<24, 24..<48, 0..<48] {
                                let key = DecodedChunkCache.Key(domain: domain, variable: variable, ensembleMember: member, previousDay: member, timeChunk: chunk, segmentStart: segment, fileTime: fileTime)
                                cache.insert(key, [Float(count)])
                                count += 1
                            }
                        }
                    }
                }
            }
        }
        count = 0
        for domain in [DomainRegistry.dwd_icon, .dwd_icon_eu] {
            for variable in ["temperature_2m", "temperature_850hPa"] {
                for member in 0..<2 {
                    for chunk in 10..<12 {
                        for segment in [0, 6, 1 << 20] {
                            for fileTime in [0..<24, 24..<48, 0..<48] {
                                let key = DecodedChunkCache.Key(domain: domain, variable: variable, ensembleMember: member, previousDay: member, timeChunk: chunk, segmentStart: segment, fileTime: fileTime)
                                #expect(cache.get(key) == [Float(count)])
                                count += 1
                            }
                        }
                    }
                }
            }
        }
    }

    @Test func variableUnionEqualityAndHashing() {
        func hash<T: Hashable>(_ value: T) -> Int {
            var hasher = Hasher()
            value.hash(into: &hasher)
            return hasher.finalize()
        }

        let p: VariableSchemaUnion<Gfs013SurfaceVariable, Gfs025Variable> = .primary(.temperature_2m)
        let s1: VariableSchemaUnion<Gfs013SurfaceVariable, Gfs025Variable> = .supplemental(.surface(.temperature_80m))
        let s2: VariableSchemaUnion<Gfs013SurfaceVariable, Gfs025Variable> = .supplemental(.pressure(.init(variable: .temperature, level: 850)))
        let s3: VariableSchemaUnion<Gfs013SurfaceVariable, Gfs025Variable> = .supplemental(.pressure(.init(variable: .temperature, level: 500)))

        #expect(p == .primary(.temperature_2m))
        #expect(p != s1)
        #expect(s1 != s2)
        #expect(s2 != s3)
        #expect(s2 == .supplemental(.pressure(.init(variable: .temperature, level: 850))))
        #expect(hash(s2) == hash(VariableSchemaUnion<Gfs013SurfaceVariable, Gfs025Variable>.supplemental(.pressure(.init(variable: .temperature, level: 850)))))
        #expect(Set([p, s1, s2, s3, s2]).count == 4)

        let spreadT = VariableOrSpread(variable: Gfs013SurfaceVariable.temperature_2m, isSpread: true)
        let plainT = VariableOrSpread(variable: Gfs013SurfaceVariable.temperature_2m, isSpread: false)
        #expect(spreadT != plainT)
        #expect(spreadT == VariableOrSpread(rawValue: "temperature_2m_spread"))
        #expect(hash(spreadT) == hash(VariableOrSpread(variable: Gfs013SurfaceVariable.temperature_2m, isSpread: true)))
    }

    @Test func levelVariableFastByteParse() {
        #expect(Gfs025PressureVariable(rawValue: "temperature_850hPa") == Gfs025PressureVariable(variable: .temperature, level: 850))
        #expect(Gfs025PressureVariable(rawValue: "temperature_+850hPa") == Gfs025PressureVariable(variable: .temperature, level: 850))
        #expect(Gfs025PressureVariable(rawValue: "temperature_850hPaextra") == Gfs025PressureVariable(variable: .temperature, level: 850))
        #expect(Gfs025PressureVariable(rawValue: "temperature_850hPa_extra") == nil)
        #expect(Gfs025PressureVariable(rawValue: "temperature_hPa") == nil)
        #expect(Gfs025PressureVariable(rawValue: "temperature_85a0hPa") == nil)
        #expect(Gfs025PressureVariable(rawValue: "temperature_99999999999999999999999hPa") == nil)
        #expect(Gfs025PressureVariable(rawValue: "temperature850hPa") == nil)
        #expect(Gfs025PressureVariable(rawValue: "temperature_850m") == nil)
        #expect(UkmoHeightVariable(rawValue: "wind_speed_100m") == UkmoHeightVariable(variable: .wind_speed, level: 100))
    }

    @Test func integrateIfNaNCheckingNaNAndSmooth() {
        var empty: [Float] = []
        let emptySmoothHasNaN = empty.integrateIfNaNSmoothCheckingNaN([])
        let emptyHasNaN = empty.integrateIfNaNCheckingNaN([])
        #expect(!emptySmoothHasNaN)
        #expect(!emptyHasNaN)

        var smooth: [Float] = [10, 10, 10, 10, .nan, .nan]
        let lower: [Float] = [2, 2, 2, 2, 2, 2]
        let smoothHasNaN = smooth.integrateIfNaNSmoothCheckingNaN(lower)
        #expect(!smoothHasNaN)
        #expect(smooth == [10, 8, 6, 4, 2, 2])

        var stillNaN: [Float] = [1, .nan, .nan]
        let stillHasNaN = stillNaN.integrateIfNaNSmoothCheckingNaN([1, .nan, 3])
        #expect(stillHasNaN)
        #expect(stillNaN[0] == 1)
        #expect(stillNaN[1].isNaN)
        #expect(stillNaN[2] == 3)

        var discrete: [Float] = [1, .nan, .nan]
        let discreteHasNaN = discrete.integrateIfNaNCheckingNaN([9, .nan, 3])
        #expect(discreteHasNaN)
        #expect(discrete[0] == 1)
        #expect(discrete[1].isNaN)
        #expect(discrete[2] == 3)

        var filled: [Float] = [.nan, .nan]
        let filledHasNaN = filled.integrateIfNaNCheckingNaN([4, 5])
        #expect(!filledHasNaN)
        #expect(filled == [4, 5])
    }

    @Test func supplementalReaderMixerRoutingAndSameType() async throws {
        final class StubReader<V: GenericVariable>: GenericReaderProtocol, @unchecked Sendable {
            typealias MixingVar = V
            var values: [V: DataAndUnit]
            var getCalls: [V] = []
            var prefetchCalls: [V] = []
            init(values: [V: DataAndUnit]) { self.values = values }
            var modelLat: Float { 42 }
            var modelLon: Float { 2 }
            var modelElevation: ElevationOrSea { .sea }
            var targetElevation: Float { 100 }
            var modelDtSeconds: Int { 3600 }
            func getStatic(type: ReaderStaticVariable) async throws -> Float? { nil }
            func releaseCache() {}
            func prefetchData(variable: V, time: TimerangeDtAndSettings) async throws {
                prefetchCalls.append(variable)
            }
            func get(variable: V, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
                getCalls.append(variable)
                return values[variable] ?? DataAndUnit(Array(repeating: .nan, count: time.time.count), variable.unit)
            }
        }

        let time = TimerangeDt(start: Timestamp(2026, 12, 16), nTime: 3, dtSeconds: 3600).toSettings()

        // Cross-schema mixer (Gfs013 + Gfs025)
        let primary = StubReader<Gfs013SurfaceVariable>(values: [
            .temperature_2m: DataAndUnit([10, 11, 12], .celsius)
        ])
        let supplemental = StubReader<Gfs025Variable>(values: [
            .pressure(.init(variable: .temperature, level: 850)): DataAndUnit([1, 2, 3], .celsius)
        ])
        let mixer = SupplementalReaderMixer(primary: primary, supplemental: supplemental)
        let t2m = try await mixer.get(variable: .primary(.temperature_2m), time: time)
        #expect(t2m.data == [10, 11, 12])
        #expect(supplemental.getCalls.isEmpty)
        let t850 = try await mixer.get(variable: .supplemental(.pressure(.init(variable: .temperature, level: 850))), time: time)
        #expect(t850.data == [1, 2, 3])
        #expect(primary.getCalls == [.temperature_2m])

        // Same-type mixer (all-NaN, some-NaN, no-NaN)
        let p2 = StubReader<Gfs013SurfaceVariable>(values: [
            .temperature_2m: DataAndUnit([10, 11, 12], .celsius),
            .cloud_cover: DataAndUnit([.nan, .nan, .nan], .percentage),
            .precipitation: DataAndUnit([1, .nan, .nan], .millimetre)
        ])
        let s2 = StubReader<Gfs013SurfaceVariable>(values: [
            .temperature_2m: DataAndUnit([99, 99, 99], .celsius),
            .cloud_cover: DataAndUnit([50, 60, 70], .percentage),
            .precipitation: DataAndUnit([5, 6, 7], .millimetre)
        ])
        let sameMixer = SupplementalReaderMixer(primary: p2, supplemental: s2)
        #expect(try await sameMixer.get(variable: .primary(.temperature_2m), time: time).data == [10, 11, 12])
        #expect(s2.getCalls.isEmpty)
        #expect(try await sameMixer.get(variable: .primary(.cloud_cover), time: time).data == [50, 60, 70])
        let mixedPrecip = try await sameMixer.get(variable: .primary(.precipitation), time: time)
        let expectedPrecip = DataAndUnit([1, .nan, .nan], .millimetre).combined(withLowerPriority: DataAndUnit([5, 6, 7], .millimetre))
        #expect(mixedPrecip.data == expectedPrecip.data)
        try await sameMixer.prefetchData(variable: .primary(.cloud_cover), time: time)
        #expect(p2.prefetchCalls == [.cloud_cover])
        #expect(s2.prefetchCalls == [.cloud_cover])
    }
}
