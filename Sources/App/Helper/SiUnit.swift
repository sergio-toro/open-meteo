import Foundation
import enum OpenMeteoSdk.openmeteo_sdk_Unit

typealias SiUnit = openmeteo_sdk_Unit

enum TemperatureUnit: String, StringEnumHashable, Codable {
    case celsius
    case fahrenheit
}

enum WindspeedUnit: String, StringEnumHashable, Codable {
    case kmh
    case mph
    case kn
    case ms
}

enum PrecipitationUnit: String, StringEnumHashable, Codable {
    case mm
    case inch
}

enum LengthUnit: String, StringEnumHashable, Codable {
    case metric
    case imperial
}

struct ApiUnits: ApiUnitsSelectable {
    let temperature_unit: TemperatureUnit?
    let windspeed_unit: WindspeedUnit?
    let wind_speed_unit: WindspeedUnit?
    let precipitation_unit: PrecipitationUnit?
    let length_unit: LengthUnit?
}

protocol ApiUnitsSelectable {
    var temperature_unit: TemperatureUnit? { get }
    var windspeed_unit: WindspeedUnit? { get }
    var wind_speed_unit: WindspeedUnit? { get }
    var precipitation_unit: PrecipitationUnit? { get }
    var length_unit: LengthUnit? { get }
}

extension SiUnit: @retroactive @unchecked Sendable {
    
}

struct DataAndUnit: Sendable {
    let data: [Float]
    let unit: SiUnit

    public init(_ data: [Float], _ unit: SiUnit) {
        self.data = data
        self.unit = unit
    }

    /// Convert a given array to target units
    /// Note: Rounding is now done in the writers
    func convertAndRound<Query: ApiUnitsSelectable>(params: Query) -> DataAndUnit {
        switch self.unit {
        case .celsius:
            guard params.temperature_unit == .fahrenheit else {
                return self
            }
            var data = self.data
            data.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    buf[i] = (buf[i] * 9 / 5) + 32
                }
            }
            return DataAndUnit(data, .fahrenheit)
        case .metrePerSecond:
            let windspeedUnit = params.windspeed_unit ?? params.wind_speed_unit ?? .kmh
            let factor: Float
            let targetUnit: SiUnit
            switch windspeedUnit {
            case .ms:
                return self
            case .kmh:
                factor = 3.6
                targetUnit = .kilometresPerHour
            case .mph:
                factor = 2.237
                targetUnit = .milesPerHour
            case .kn:
                factor = 1.94384
                targetUnit = .knots
            }
            var data = self.data
            data.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    buf[i] *= factor
                }
            }
            return DataAndUnit(data, targetUnit)
        case .millimetre:
            let precipitationUnit = params.precipitation_unit ?? (params.length_unit == .imperial ? .inch : nil)
            guard precipitationUnit == .inch else {
                return self
            }
            var data = self.data
            data.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    buf[i] /= 25.4
                }
            }
            return DataAndUnit(data, .inch)
        case .centimetre:
            let precipitationUnit = params.precipitation_unit ?? (params.length_unit == .imperial ? .inch : nil)
            guard precipitationUnit == .inch else {
                return self
            }
            var data = self.data
            data.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    buf[i] /= 2.54
                }
            }
            return DataAndUnit(data, .inch)
        case .metre:
            let precipitationUnit = params.precipitation_unit ?? (params.length_unit == .imperial ? .inch : nil)
            guard precipitationUnit == .inch else {
                return self
            }
            var data = self.data
            data.withUnsafeMutableBufferPointer { buf in
                for i in 0..<buf.count {
                    buf[i] *= 3.280839895
                }
            }
            return DataAndUnit(data, .feet)
        default:
            return self
        }
    }
}
