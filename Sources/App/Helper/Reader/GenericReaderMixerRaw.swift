import Foundation
import Synchronization

protocol GenericVariableMixable: RawRepresentableString {
    /// True if a reader returns nil or only missing values for this variable when its domain stores no time series.
    /// False for variables computed from time and position alone, like `is_day`.
    var requiresStoredData: Bool { get }
}

extension GenericVariableMixable {
    var requiresStoredData: Bool { false }
}

/// Mix differnet domains together, that offer the same or similar variable set
protocol GenericReaderMixerRaw: GenericReaderProtocol {
    associatedtype Reader: GenericReaderProtocol

    var reader: [Reader] { get }
    init(reader: [Reader])
}

struct GenericReaderMixerSameVariableType<Reader: GenericReaderProtocol>: GenericReaderMixerRaw, GenericReaderProtocol {
    typealias MixingVar = Reader.MixingVar

    let reader: [Reader]
}

private final class SupplementalVariableResolver<
    PrimaryVar: GenericVariable,
    SupplementalVar: GenericVariable
>: @unchecked Sendable {
    typealias UnionVar = VariableSchemaUnion<PrimaryVar, SupplementalVar>
    typealias Entry = (primary: PrimaryVar?, supplemental: SupplementalVar?)

    private let lock = Mutex<[UnionVar: Entry]>([:])

    func snapshot() -> [UnionVar: Entry] {
        lock.withLock { $0 }
    }

    func resolveMiss(_ variable: UnionVar) -> Entry {
        lock.withLock { entries in
            if let existing = entries[variable] {
                return existing
            }
            if entries.isEmpty {
                entries.reserveCapacity(64)
            }
            let raw = variable.rawValue
            let entry: Entry = (PrimaryVar(rawValue: raw), SupplementalVar(rawValue: raw))
            entries[variable] = entry
            return entry
        }
    }
}

private enum SupplementalVariableResolverRegistry {
    private struct Key: Hashable {
        let primary: ObjectIdentifier
        let supplemental: ObjectIdentifier
    }

    private static let resolvers = Mutex<[Key: any AnyObject & Sendable]>([:])

    static func resolver<Primary: GenericVariable, Supplemental: GenericVariable>(
        for primary: Primary.Type,
        and supplemental: Supplemental.Type
    ) -> SupplementalVariableResolver<Primary, Supplemental> {
        let key = Key(primary: ObjectIdentifier(primary), supplemental: ObjectIdentifier(supplemental))
        return resolvers.withLock { map in
            if let existing = map[key] as? SupplementalVariableResolver<Primary, Supplemental> {
                return existing
            }
            let created = SupplementalVariableResolver<Primary, Supplemental>()
            map[key] = created
            return created
        }
    }
}

/// Concrete typed mixer for a primary raw reader and an optional supplemental raw reader.
/// Eliminates existential dispatch and per-read `rawValue` formatting/parsing round-trips.
struct SupplementalReaderMixer<
    PrimaryReader: GenericReaderProtocol,
    SupplementalReader: GenericReaderProtocol
>: GenericReaderProtocol
where PrimaryReader.MixingVar: GenericVariable, SupplementalReader.MixingVar: GenericVariable {
    typealias MixingVar = VariableSchemaUnion<PrimaryReader.MixingVar, SupplementalReader.MixingVar>
    private typealias Entry = (primary: PrimaryReader.MixingVar?, supplemental: SupplementalReader.MixingVar?)

    let primary: PrimaryReader
    let supplemental: SupplementalReader?
    private let isSameType: Bool
    private let resolver: SupplementalVariableResolver<PrimaryReader.MixingVar, SupplementalReader.MixingVar>?
    private let snapshot: [MixingVar: Entry]

    init(primary: PrimaryReader, supplemental: SupplementalReader?) {
        self.primary = primary
        self.supplemental = supplemental
        if PrimaryReader.MixingVar.self == SupplementalReader.MixingVar.self {
            self.isSameType = true
            self.resolver = nil
            self.snapshot = [:]
        } else {
            self.isSameType = false
            let r = SupplementalVariableResolverRegistry.resolver(
                for: PrimaryReader.MixingVar.self,
                and: SupplementalReader.MixingVar.self
            )
            self.resolver = r
            self.snapshot = r.snapshot()
        }
    }

    var modelLat: Float { primary.modelLat }
    var modelLon: Float { primary.modelLon }
    var modelElevation: ElevationOrSea { primary.modelElevation }
    var targetElevation: Float { primary.targetElevation }
    var modelDtSeconds: Int { primary.modelDtSeconds }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        try await primary.getStatic(type: type)
    }

    func releaseCache() {
        primary.releaseCache()
        supplemental?.releaseCache()
    }

    @inline(__always)
    private func resolve(_ variable: MixingVar) -> Entry {
        if isSameType {
            switch variable {
            case .primary(let p):
                return (p, p as? SupplementalReader.MixingVar)
            case .supplemental(let s):
                return (s as? PrimaryReader.MixingVar, s)
            }
        }
        if let cached = snapshot[variable] {
            return cached
        }
        guard let resolver else {
            return (nil, nil)
        }
        return resolver.resolveMiss(variable)
    }

    func prefetchData(variable: MixingVar, time: TimerangeDtAndSettings) async throws {
        let resolved = resolve(variable)
        if let supplemental, let s = resolved.supplemental {
            try await supplemental.prefetchData(variable: s, time: time)
        }
        if let p = resolved.primary {
            try await primary.prefetchData(variable: p, time: time)
        }
    }

    func get(variable: MixingVar, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        let resolved = resolve(variable)
        if let p = resolved.primary {
            let primaryData = try await primary.get(variable: p, time: time)
            guard let supplemental, let s = resolved.supplemental else {
                return primaryData
            }
            switch primaryData.data.nanStatus() {
            case .none:
                return primaryData
            case .all:
                let supplementalData = try await supplemental.get(variable: s, time: time)
                return DataAndUnit(supplementalData.data, primaryData.unit)
            case .some:
                let supplementalData = try await supplemental.get(variable: s, time: time)
                return primaryData.combinedKnownSomeNaN(withLowerPriority: supplementalData).data
            }
        }
        if let supplemental, let s = resolved.supplemental {
            return try await supplemental.get(variable: s, time: time)
        }
        return DataAndUnit(Array(repeating: .nan, count: time.time.count), variable.unit)
    }
}

/// Mixes raw readers with different explicit variable schemas by their common raw names.
struct GenericReaderMixerByVariableName<Variable: GenericVariable>: GenericReaderProtocol {
    typealias MixingVar = Variable

    /// Lowest to highest priority.
    let reader: [any GenericReaderProtocol]

    var modelLat: Float { reader.last?.modelLat ?? .nan }
    var modelLon: Float { reader.last?.modelLon ?? .nan }
    var modelElevation: ElevationOrSea { reader.last?.modelElevation ?? .noData }
    var targetElevation: Float { reader.last?.targetElevation ?? .nan }
    var modelDtSeconds: Int { reader.last?.modelDtSeconds ?? 3600 }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        try await reader.last?.getStatic(type: type)
    }

    func releaseCache() {
        for reader in reader {
            reader.releaseCache()
        }
    }

    func prefetchData(variable: Variable, time: TimerangeDtAndSettings) async throws {
        for reader in reader {
            _ = try await reader.prefetchData(mixed: variable.rawValue, time: time)
        }
    }

    func get(variable: Variable, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        var result: DataAndUnit?
        var resultStatus: FloatNaNStatus = .some
        for reader in reader.reversed() {
            guard let value = try await reader.get(mixed: variable.rawValue, time: time) else {
                continue
            }
            if let current = result {
                if resultStatus == .all {
                    let status = value.data.nanStatus()
                    let next = DataAndUnit(value.data, current.unit)
                    if status == .none {
                        return next
                    }
                    result = next
                    resultStatus = status
                } else {
                    let combined = current.combinedKnownSomeNaN(withLowerPriority: value)
                    if !combined.hasNaN {
                        return combined.data
                    }
                    result = combined.data
                    resultStatus = .some
                }
            } else {
                let status = value.data.nanStatus()
                if status == .none {
                    return value
                }
                result = value
                resultStatus = status
            }
        }
        return result ?? DataAndUnit(Array(repeating: .nan, count: time.time.count), variable.unit)
    }
}

extension GenericReaderMixerRaw {
    var modelLat: Float {
        reader.last?.modelLat ?? .nan
    }
    var modelLon: Float {
        reader.last?.modelLon ?? .nan
    }
    var modelElevation: ElevationOrSea {
        reader.last?.modelElevation ?? .noData
    }
    var targetElevation: Float {
        reader.last?.targetElevation ?? .nan
    }
    var modelDtSeconds: Int {
        reader.last?.modelDtSeconds ?? 3600
    }

    func releaseCache() {
        for reader in reader {
            reader.releaseCache()
        }
    }

    func prefetchData(variable: Reader.MixingVar, time: TimerangeDtAndSettings) async throws {
        for reader in reader {
            try await reader.prefetchData(variable: variable, time: time)
        }
    }

    func prefetchData(variables: [Reader.MixingVar], time: TimerangeDtAndSettings) async throws {
        for variable in variables {
            try await prefetchData(variable: variable, time: time)
        }
    }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        return try await reader.last?.getStatic(type: type)
    }

    func get(variable: Reader.MixingVar, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        if reader.count == 1 {
            return try await reader[0].get(variable: variable, time: time)
        }
        // Last reader return highest resolution data. therefore reverse iteration
        // Integrate now lower resolution models
        var result: DataAndUnit?
        var resultStatus: FloatNaNStatus = .some
        // default case, just place new data in 1:1
        for r in reader.reversed() {
            let d = try await r.get(variable: variable, time: time)
            if let current = result {
                if resultStatus == .all {
                    let status = d.data.nanStatus()
                    let next = DataAndUnit(d.data, current.unit)
                    if status == .none {
                        return next
                    }
                    result = next
                    resultStatus = status
                } else {
                    let combined = current.combinedKnownSomeNaN(withLowerPriority: d)
                    if !combined.hasNaN {
                        return combined.data
                    }
                    result = combined.data
                    resultStatus = .some
                }
            } else {
                let status = d.data.nanStatus()
                if status == .none {
                    return d
                }
                result = d
                resultStatus = status
            }
        }
        guard let result else {
            fatalError("Expected data in mixer for variable \(variable)")
        }
        return result
    }
}

extension VariableOrDerived: GenericVariableMixable where Raw: GenericVariableMixable, Derived: GenericVariableMixable {
}

fileprivate enum FloatNaNStatus {
    case none
    case some
    case all
}

extension DataAndUnit {
    /// Combines this higher-priority result with lower-priority data where needed.
    func combined(withLowerPriority other: DataAndUnit) -> DataAndUnit {
        switch self.data.nanStatus() {
        case .none:
            return self
        case .all:
            return DataAndUnit(other.data, unit)
        case .some:
            return combinedKnownSomeNaN(withLowerPriority: other).data
        }
    }

    fileprivate func combinedKnownSomeNaN(withLowerPriority other: DataAndUnit) -> (data: DataAndUnit, hasNaN: Bool) {
        var data = self.data
        let remainingNaN: Bool
        if [.wmoCode, .dimensionless].contains(unit) {
            remainingNaN = data.integrateIfNaNCheckingNaN(other.data)
        } else {
            remainingNaN = data.integrateIfNaNSmoothCheckingNaN(other.data)
        }
        return (DataAndUnit(data, unit), remainingNaN)
    }
}

extension Array where Element == Float {
    @inline(__always)
    fileprivate func nanStatus() -> FloatNaNStatus {
        withUnsafeBufferPointer { buf in
            let count = buf.count
            guard count > 0 else { return .none }
            let firstIsNaN = buf[0].isNaN
            for i in 1..<count {
                if buf[i].isNaN != firstIsNaN {
                    return .some
                }
            }
            return firstIsNaN ? .all : .none
        }
    }

    // Integrate another array if the current array has NaN values and smooth over 3 timesteps
    mutating func integrateIfNaNSmooth(_ other: [Float]) {
        _ = integrateIfNaNSmoothCheckingNaN(other)
    }

    /// Integrates `other` into NaN positions with 3-step smoothing and returns true if any NaN remains.
    @discardableResult
    mutating func integrateIfNaNSmoothCheckingNaN(_ other: [Float]) -> Bool {
        let count = self.count
        assert(count == other.count)
        guard count > 0 else { return false }
        let width = 3
        let widthPlus1 = Float(width + 1)
        return self.withUnsafeMutableBufferPointer { dst in
            other.withUnsafeBufferPointer { src in
                var stepsSinceNaN = width
                var hasNaN = false
                var x = count
                while x > 0 {
                    x &-= 1
                    stepsSinceNaN = stepsSinceNaN < width ? stepsSinceNaN &+ 1 : width &+ 1
                    let o = src[x]
                    let s = dst[x]
                    if o.isNaN {
                        if s.isNaN {
                            hasNaN = true
                        }
                        continue
                    }
                    if s.isNaN {
                        stepsSinceNaN = 0
                        dst[x] = o
                        continue
                    }
                    if stepsSinceNaN > width {
                        continue
                    }
                    let blended = (o * Float(width + 1 - stepsSinceNaN) + s * Float(stepsSinceNaN)) / widthPlus1
                    dst[x] = blended
                    if blended.isNaN {
                        hasNaN = true
                    }
                }
                return hasNaN
            }
        }
    }

    mutating func integrateIfNaN(_ other: [Float]) {
        _ = integrateIfNaNCheckingNaN(other)
    }

    /// Integrates `other` into NaN positions and returns true if any NaN remains.
    @discardableResult
    mutating func integrateIfNaNCheckingNaN(_ other: [Float]) -> Bool {
        let count = self.count
        assert(count == other.count)
        guard count > 0 else { return false }
        return self.withUnsafeMutableBufferPointer { dst in
            other.withUnsafeBufferPointer { src in
                var hasNaN = false
                for x in 0..<count {
                    let s = dst[x]
                    if !s.isNaN {
                        continue
                    }
                    let o = src[x]
                    if o.isNaN {
                        hasNaN = true
                    } else {
                        dst[x] = o
                    }
                }
                return hasNaN
            }
        }
    }
    mutating func integrateIfNaNDeltaCoded(_ other: [Float]) {
        assert(self.count == other.count)
        for x in other.indices {
            if other[x].isNaN || !self[x].isNaN {
                continue
            }
            if x > 0 {
                self[x] = other[x - 1] - other[x]
            } else {
                self[x] = other[x]
            }
        }
    }
}
