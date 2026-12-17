import Foundation

protocol GenericVariableMixable: RawRepresentableString {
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
        for reader in reader.reversed() {
            guard let value = try await reader.get(mixed: variable.rawValue, time: time) else {
                continue
            }
            result = result?.combined(withLowerPriority: value) ?? value
            if result?.data.containsNaN() == false {
                break
            }
        }
        return result ?? DataAndUnit(Array(repeating: .nan, count: time.time.count), variable.unit)
    }
}

/// Request-scoped memoized variable mapping from `PrimaryVariable` to `SupplementalVariable?`.
final class SupplementalVariableMap<PrimaryVariable: GenericVariable, SupplementalVariable: GenericVariable> {
    private var primaryToSupplemental = [PrimaryVariable: SupplementalVariable?]()

    func supplemental(for primary: PrimaryVariable) -> SupplementalVariable? {
        if let cached = primaryToSupplemental[primary] {
            return cached
        }
        let resolved = SupplementalVariable(rawValue: primary.rawValue)
        primaryToSupplemental[primary] = .some(resolved)
        return resolved
    }
}

/// Typed two-domain raw mixer for `SupplementalReaderGroup` that avoids existential dispatch and
/// per-location string formatting/parsing on `VariableSchemaUnion`.
struct SupplementalReaderMixer<
    PrimaryReader: GenericReaderProtocol,
    SupplementalReader: GenericReaderProtocol
>: GenericReaderProtocol where PrimaryReader.MixingVar: GenericVariable, SupplementalReader.MixingVar: GenericVariable {
    typealias PrimaryVariable = PrimaryReader.MixingVar
    typealias SupplementalVariable = SupplementalReader.MixingVar
    typealias MixingVar = VariableSchemaUnion<PrimaryVariable, SupplementalVariable>

    let primary: PrimaryReader
    let supplemental: SupplementalReader?
    let variableMap: SupplementalVariableMap<PrimaryVariable, SupplementalVariable>

    var modelLat: Float { primary.modelLat }
    var modelLon: Float { primary.modelLon }
    var modelElevation: ElevationOrSea { primary.modelElevation }
    var targetElevation: Float { primary.targetElevation }
    var modelDtSeconds: Int { primary.modelDtSeconds }

    func getStatic(type: ReaderStaticVariable) async throws -> Float? {
        try await primary.getStatic(type: type)
    }

    func releaseCache() {
        supplemental?.releaseCache()
        primary.releaseCache()
    }

    func prefetchData(variable: MixingVar, time: TimerangeDtAndSettings) async throws {
        switch variable {
        case .primary(let p):
            if let supplemental, let s = variableMap.supplemental(for: p) {
                try await supplemental.prefetchData(variable: s, time: time)
            }
            try await primary.prefetchData(variable: p, time: time)
        case .supplemental(let s):
            try await supplemental?.prefetchData(variable: s, time: time)
        }
    }

    func get(variable: MixingVar, time: TimerangeDtAndSettings) async throws -> DataAndUnit {
        switch variable {
        case .primary(let p):
            let primaryValue = try await primary.get(variable: p, time: time)
            if !primaryValue.data.containsNaN() {
                return primaryValue
            }
            guard let supplemental, let s = variableMap.supplemental(for: p) else {
                return primaryValue
            }
            let supplementalValue = try await supplemental.get(variable: s, time: time)
            return primaryValue.combined(withLowerPriority: supplementalValue)
        case .supplemental(let s):
            guard let supplemental else {
                return DataAndUnit(Array(repeating: .nan, count: time.time.count), variable.unit)
            }
            return try await supplemental.get(variable: s, time: time)
        }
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
        // Last reader return highest resolution data. therefore reverse iteration
        // Integrate now lower resolution models
        var result: DataAndUnit?
        // default case, just place new data in 1:1
        for r in reader.reversed() {
            let d = try await r.get(variable: variable, time: time)
            result = result?.combined(withLowerPriority: d) ?? d
            if result?.data.containsNaN() == false {
                break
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

extension DataAndUnit {
    /// Combines this higher-priority result with lower-priority data where needed.
    func combined(withLowerPriority other: DataAndUnit) -> DataAndUnit {
        var data = self.data
        if [.wmoCode, .dimensionless].contains(unit) {
            data.integrateIfNaN(other.data)
        } else {
            data.integrateIfNaNSmooth(other.data)
        }
        return DataAndUnit(data, unit)
    }
}

extension Array where Element == Float {
    // Integrate another array if the current array has NaN values and smooth over 3 timesteps
    mutating func integrateIfNaNSmooth(_ other: [Float]) {
        assert(self.count == other.count)
        let width = 3
        var stepsSinceNaN: Int = width
        for x in other.indices.reversed() {
            stepsSinceNaN += 1
            if other[x].isNaN {
                continue
            }
            if self[x].isNaN {
                stepsSinceNaN = 0
                self[x] = other[x]
                continue
            }
            if stepsSinceNaN > width {
                continue
            }
            self[x] = (other[x] * (Float(width + 1 - stepsSinceNaN)) + self[x] * Float(stepsSinceNaN)) / Float(width+1)
        }
    }
    mutating func integrateIfNaN(_ other: [Float]) {
        assert(self.count == other.count)
        for x in other.indices {
            if other[x].isNaN || !self[x].isNaN {
                continue
            }
            self[x] = other[x]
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
