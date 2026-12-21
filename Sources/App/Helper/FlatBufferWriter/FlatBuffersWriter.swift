import Foundation
import FlatBuffers
import Vapor
import OpenMeteoSdk

extension ForecastapiResult {
    /// Convert data into a FlatBuffers scheme far fast binary encoding and transfer
    /// Each `ForecastapiResult` is converted indifuavually into an flatbuffer message -> very long time-VariableWithValues require a lot of memory
    /// Data is using `size prefixed` flatbuffers to allow streaming of multiple messages for multiple locations
    func toFlatbuffersResponse(fixedGenerationTime: Double?, concurrencySlot: Int?, prefetchLookAhead: Int = OpenMeteo.prefetchLookAhead, logger: Logger) throws -> Response {
        // First excution outside stream, to capture potential errors better
        // var first = try self.first?()
        let response = Response(body: .init(asyncStream: { writer in
            try await writer.submit(concurrencySlot: concurrencySlot, logger: logger) { b in
                // TODO: Zero-copy for flatbuffer to NIO bytebuffer conversion. Probably writing an optimised flatbuffer encoder would be better.
                // TODO: Estimate initial buffer size
                let initialSize = Int32(results.count > 1 ? 65536 : 4096)
                var fbb = FlatBufferBuilder(initialSize: initialSize)
                let precomputedMetas = FlatBuffersRequestMetas(variables, orderedColumns: Model.self == MultiDomainsReader.self)
                var offsets = [Offset]()
                var timestampScratch = [Int64]()
                for (i, location) in results.enumerated() {
                    if prefetchLookAhead > 0, prefetchLookAhead < results.count - i {
                        try await prefetchLocation(at: i + prefetchLookAhead)
                    }
                    for model in location.results {
                        try await model.writeToFlatbuffer(
                            &fbb,
                            variables: variables,
                            precomputedMetas: precomputedMetas,
                            offsets: &offsets,
                            timestampScratch: &timestampScratch,
                            timezone: location.timezone,
                            fixedGenerationTime: fixedGenerationTime,
                            locationId: location.locationId
                        )
                        let buffer = fbb.buffer
                        buffer.withUnsafeBytes(body: { ptr in
                            b.buffer.writeBytes(UnsafeRawBufferPointer(start: ptr.baseAddress?.advanced(by: buffer.reader), count: Int(buffer.size)))
                        })
                        fbb.clear(keepingCapacity: true)
                        try await b.flushIfRequired()
                    }
                    location.releaseCache()
                }
            }
        }))
        response.headers.replaceOrAdd(name: .contentType, value: "application/octet-stream")
        return response
    }
}

/// Encode meta data for flatbuffer variables
struct FlatBufferVariableMeta {
    let variable: openmeteo_sdk_Variable
    var aggregation: openmeteo_sdk_Aggregation
    let probability: openmeteo_sdk_Probability
    let altitude: Int16
    let pressureLevel: Int16
    let depth: Int16
    let depthTo: Int16
    let previousDay: Int16

    init(variable: openmeteo_sdk_Variable, aggregation: openmeteo_sdk_Aggregation = .none_, probability: openmeteo_sdk_Probability = .none_, altitude: Int16 = 0, pressureLevel: Int16 = 0, depth: Int16 = 0, depthTo: Int16 = 0, previousDay: Int16 = 0) {
        self.variable = variable
        self.aggregation = aggregation
        self.probability = probability
        self.altitude = altitude
        self.pressureLevel = pressureLevel
        self.depth = depth
        self.depthTo = depthTo
        self.previousDay = previousDay
    }

    fileprivate func encodeToFlatBuffers(_ fbb: inout FlatBufferBuilder) {
        if variable.rawValue != 0 {
            openmeteo_sdk_VariableWithValues.add(variable: variable, &fbb)
        }
        if aggregation.rawValue != 0 {
            openmeteo_sdk_VariableWithValues.add(aggregation: aggregation, &fbb)
        }
        if altitude != 0 {
            openmeteo_sdk_VariableWithValues.add(altitude: altitude, &fbb)
        }
        if pressureLevel != 0 {
            openmeteo_sdk_VariableWithValues.add(pressureLevel: pressureLevel, &fbb)
        }
        if depth != 0 {
            openmeteo_sdk_VariableWithValues.add(depth: depth, &fbb)
        }
        if depthTo != 0 {
            openmeteo_sdk_VariableWithValues.add(depthTo: depthTo, &fbb)
        }
        if previousDay != 0 {
            openmeteo_sdk_VariableWithValues.add(previousDay: previousDay, &fbb)
        }
        if probability.rawValue != 0 {
            openmeteo_sdk_VariableWithValues.add(probability: probability, &fbb)
        }
    }
}

extension VariableOrDerived: FlatBuffersVariable where Raw: FlatBuffersVariable, Derived: FlatBuffersVariable {
    func getFlatBuffersMeta() -> FlatBufferVariableMeta {
        switch self {
        case .raw(let raw):
            return raw.getFlatBuffersMeta()
        case .derived(let derived):
            return derived.getFlatBuffersMeta()
        }
    }
}

/// Precomputed FlatBuffers metadata per requested section to avoid recomputing it for every location.
fileprivate struct FlatBuffersRequestMetas {
    let hourly: [FlatBufferVariableMeta]?
    let minutely15: [FlatBufferVariableMeta]?
    let daily: [FlatBufferVariableMeta]?
    let monthly: [FlatBufferVariableMeta]?
    let weekly: [FlatBufferVariableMeta]?
    let current: [FlatBufferVariableMeta]?

    init<Model: ModelFlatbufferSerialisable>(_ variables: ForecastapiResult<Model>.RequestVariables, orderedColumns: Bool) {
        guard orderedColumns else {
            self.hourly = nil
            self.minutely15 = nil
            self.daily = nil
            self.monthly = nil
            self.weekly = nil
            self.current = nil
            return
        }
        self.hourly = variables.hourlyVariables?.map { $0.getFlatBuffersMeta() }
        self.minutely15 = variables.minutely15Variables?.map { $0.getFlatBuffersMeta() }
        self.daily = variables.dailyVariables?.map { $0.getFlatBuffersMeta() }
        self.monthly = variables.monthlyVariables?.map { $0.getFlatBuffersMeta() }
        self.weekly = variables.weeklyVariables?.map { $0.getFlatBuffersMeta() }
        self.current = variables.currentVariables?.map { $0.getFlatBuffersMeta() }
    }
}

extension ApiArray {
    func encodeFlatBuffers(_ fbb: inout FlatBufferBuilder, timestampScratch: inout [Int64]) -> Offset {
        switch self {
        case .float(let values):
            return fbb.createVector(values)
        case .timestamp(let values):
            timestampScratch.removeAll(keepingCapacity: true)
            timestampScratch.reserveCapacity(values.count)
            for value in values {
                timestampScratch.append(Int64(value.timeIntervalSince1970))
            }
            return fbb.createVector(timestampScratch)
        }
    }
}

extension ApiColumn where Variable: FlatBuffersVariable {
    static func encodeFlatBuffers(
        _ columns: [Self],
        _ fbb: inout FlatBufferBuilder,
        memberOffset: Int,
        precomputedMetas: [FlatBufferVariableMeta]?,
        offsets: inout [Offset],
        timestampScratch: inout [Int64]
    ) -> Offset {
        offsets.removeAll(keepingCapacity: true)
        offsets.reserveCapacity(columns.count)
        let usePrecomputed = precomputedMetas.map { $0.count == columns.count } ?? false
        for colIndex in columns.indices {
            let c = columns[colIndex]
            let meta = usePrecomputed ? precomputedMetas![colIndex] : c.variable.getFlatBuffersMeta()
            let memberCount = c.variables.count
            if memberCount == 1 {
                let v = c.variables[0]
                let data = v.encodeFlatBuffers(&fbb, timestampScratch: &timestampScratch)
                let variableWithValues = openmeteo_sdk_VariableWithValues.startVariableWithValues(&fbb)
                meta.encodeToFlatBuffers(&fbb)
                openmeteo_sdk_VariableWithValues.add(unit: c.unit, &fbb)
                switch v {
                case .float:
                    openmeteo_sdk_VariableWithValues.addVectorOf(values: data, &fbb)
                case .timestamp:
                    openmeteo_sdk_VariableWithValues.addVectorOf(valuesInt64: data, &fbb)
                }
                offsets.append(openmeteo_sdk_VariableWithValues.endVariableWithValues(&fbb, start: variableWithValues))
            } else {
                for member in 0..<memberCount {
                    let v = c.variables[member]
                    let data = v.encodeFlatBuffers(&fbb, timestampScratch: &timestampScratch)
                    let variableWithValues = openmeteo_sdk_VariableWithValues.startVariableWithValues(&fbb)
                    meta.encodeToFlatBuffers(&fbb)
                    openmeteo_sdk_VariableWithValues.add(unit: c.unit, &fbb)
                    openmeteo_sdk_VariableWithValues.add(ensembleMember: Int16(member + memberOffset), &fbb)
                    switch v {
                    case .float:
                        openmeteo_sdk_VariableWithValues.addVectorOf(values: data, &fbb)
                    case .timestamp:
                        openmeteo_sdk_VariableWithValues.addVectorOf(valuesInt64: data, &fbb)
                    }
                    offsets.append(openmeteo_sdk_VariableWithValues.endVariableWithValues(&fbb, start: variableWithValues))
                }
            }
        }
        return fbb.createVector(ofOffsets: offsets)
    }
}


extension ApiSection where Variable: FlatBuffersVariable {
    func encodeFlatBuffers(
        _ fbb: inout FlatBufferBuilder,
        memberOffset: Int,
        precomputedMetas: [FlatBufferVariableMeta]?,
        offsets: inout [Offset],
        timestampScratch: inout [Int64]
    ) -> Offset {
        let offsetsVector = ApiColumn.encodeFlatBuffers(columns, &fbb, memberOffset: memberOffset, precomputedMetas: precomputedMetas, offsets: &offsets, timestampScratch: &timestampScratch)
        return openmeteo_sdk_VariablesWithTime.createVariablesWithTime(
            &fbb,
            time: Int64(time.range.lowerBound.timeIntervalSince1970),
            timeEnd: Int64(time.range.upperBound.timeIntervalSince1970),
            interval: Int32(time.dtSeconds),
            variablesVectorOffset: offsetsVector
        )
    }

    func encodeMonthlyFlatBuffers(
        _ fbb: inout FlatBufferBuilder,
        memberOffset: Int,
        precomputedMetas: [FlatBufferVariableMeta]?,
        offsets: inout [Offset],
        timestampScratch: inout [Int64]
    ) -> Offset {
        let offsetsVector = ApiColumn.encodeFlatBuffers(columns, &fbb, memberOffset: memberOffset, precomputedMetas: precomputedMetas, offsets: &offsets, timestampScratch: &timestampScratch)
        let yearMonth = time.range.lowerBound.toYearMonth()
        return openmeteo_sdk_VariablesWithMonth.createVariablesWithMonth(
            &fbb,
            year: Int16(yearMonth.year),
            month: Int8(yearMonth.month),
            count: Int32(time.count),
            variablesVectorOffset: offsetsVector
        )
    }
}

extension ApiSectionSingle where Variable: FlatBuffersVariable {
    func encodeFlatBuffers(
        _ fbb: inout FlatBufferBuilder,
        precomputedMetas: [FlatBufferVariableMeta]?,
        offsets: inout [Offset]
    ) -> Offset {
        offsets.removeAll(keepingCapacity: true)
        offsets.reserveCapacity(columns.count)
        let usePrecomputed = precomputedMetas.map { $0.count == columns.count } ?? false
        for colIndex in columns.indices {
            let c = columns[colIndex]
            let meta = usePrecomputed ? precomputedMetas![colIndex] : c.variable.getFlatBuffersMeta()
            let variableWithValues = openmeteo_sdk_VariableWithValues.startVariableWithValues(&fbb)
            meta.encodeToFlatBuffers(&fbb)
            openmeteo_sdk_VariableWithValues.add(unit: c.unit, &fbb)
            openmeteo_sdk_VariableWithValues.add(value: c.value, &fbb)
            offsets.append(openmeteo_sdk_VariableWithValues.endVariableWithValues(&fbb, start: variableWithValues))
        }
        let offsetsVector = fbb.createVector(ofOffsets: offsets)
        return openmeteo_sdk_VariablesWithTime.createVariablesWithTime(
            &fbb,
            time: Int64(time.timeIntervalSince1970),
            timeEnd: Int64(time.timeIntervalSince1970 + dtSeconds),
            interval: Int32(dtSeconds),
            variablesVectorOffset: offsetsVector
        )
    }
}

extension ModelFlatbufferSerialisable {
    func writeToFlatbuffer(_ fbb: inout FlatBufferBuilder, variables: ForecastapiResult<Self>.RequestVariables, timezone: TimezoneWithOffset, fixedGenerationTime: Double?, locationId: Int) async throws {
        var offsets = [Offset]()
        var timestampScratch = [Int64]()
        try await writeToFlatbuffer(&fbb, variables: variables, precomputedMetas: nil, offsets: &offsets, timestampScratch: &timestampScratch, timezone: timezone, fixedGenerationTime: fixedGenerationTime, locationId: locationId)
    }

    fileprivate func writeToFlatbuffer(
        _ fbb: inout FlatBufferBuilder,
        variables: ForecastapiResult<Self>.RequestVariables,
        precomputedMetas: FlatBuffersRequestMetas?,
        offsets: inout [Offset],
        timestampScratch: inout [Int64],
        timezone: TimezoneWithOffset,
        fixedGenerationTime: Double?,
        locationId: Int
    ) async throws {
        let generationTimeStart = Date()
        let hourly: Offset
        if variables.hourlyVariables != nil, let section = try await self.hourly(variables: variables.hourlyVariables) {
            hourly = section.encodeFlatBuffers(&fbb, memberOffset: Self.memberOffset, precomputedMetas: precomputedMetas?.hourly, offsets: &offsets, timestampScratch: &timestampScratch)
        } else {
            hourly = Offset()
        }
        let minutely15: Offset
        if variables.minutely15Variables != nil, let section = try await self.minutely15(variables: variables.minutely15Variables) {
            minutely15 = section.encodeFlatBuffers(&fbb, memberOffset: Self.memberOffset, precomputedMetas: precomputedMetas?.minutely15, offsets: &offsets, timestampScratch: &timestampScratch)
        } else {
            minutely15 = Offset()
        }
        let daily: Offset
        if variables.dailyVariables != nil, let section = try await self.daily(variables: variables.dailyVariables) {
            daily = section.encodeFlatBuffers(&fbb, memberOffset: Self.memberOffset, precomputedMetas: precomputedMetas?.daily, offsets: &offsets, timestampScratch: &timestampScratch)
        } else {
            daily = Offset()
        }
        let monthly: Offset
        if variables.monthlyVariables != nil, let section = try await self.monthly(variables: variables.monthlyVariables) {
            monthly = section.encodeMonthlyFlatBuffers(&fbb, memberOffset: Self.memberOffset, precomputedMetas: precomputedMetas?.monthly, offsets: &offsets, timestampScratch: &timestampScratch)
        } else {
            monthly = Offset()
        }
        let weekly: Offset
        if variables.weeklyVariables != nil, let section = try await self.weekly(variables: variables.weeklyVariables) {
            weekly = section.encodeMonthlyFlatBuffers(&fbb, memberOffset: Self.memberOffset, precomputedMetas: precomputedMetas?.weekly, offsets: &offsets, timestampScratch: &timestampScratch)
        } else {
            weekly = Offset()
        }
        let current: Offset
        if variables.currentVariables != nil, let section = try await self.current(variables: variables.currentVariables) {
            current = section.encodeFlatBuffers(&fbb, precomputedMetas: precomputedMetas?.current, offsets: &offsets)
        } else {
            current = Offset()
        }
        let generationTimeMs = fixedGenerationTime ?? (Date().timeIntervalSince(generationTimeStart) * 1000)

        let result = openmeteo_sdk_WeatherApiResponse.createWeatherApiResponse(
            &fbb,
            latitude: latitude,
            longitude: longitude,
            elevation: elevation ?? .nan,
            generationTimeMilliseconds: Float32(generationTimeMs),
            locationId: Int64(locationId),
            model: self.flatBufferModel,
            utcOffsetSeconds: Int32(timezone.utcOffsetSeconds),
            timezoneOffset: timezone.identifier == "GMT" ? Offset() : fbb.create(string: timezone.identifier),
            timezoneAbbreviationOffset: timezone.abbreviation == "GMT" ? Offset() : fbb.create(string: timezone.abbreviation),
            currentOffset: current,
            dailyOffset: daily,
            hourlyOffset: hourly,
            minutely15Offset: minutely15,
            monthlyOffset: monthly,
            weeklyOffset: weekly
        )
        fbb.finish(offset: result, addPrefix: true)
    }
}
