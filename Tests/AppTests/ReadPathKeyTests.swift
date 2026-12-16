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
}
