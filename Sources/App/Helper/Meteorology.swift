import Foundation
import CHelper

enum Meteorology {
    /// Calculate windspeed from u/v components
    @inlinable static func windspeed(u: Float, v: Float) -> Float {
        return sqrt(u * u + v * v)
    }

    /// Calculate windspeed from u/v component arrays without zip/map overhead
    @inlinable static func windspeed(u: [Float], v: [Float]) -> [Float] {
        let n = Swift.min(u.count, v.count)
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            u.withUnsafeBufferPointer { uPtr in
                v.withUnsafeBufferPointer { vPtr in
                    for i in 0..<n {
                        let ui = uPtr[i]
                        let vi = vPtr[i]
                        out[i] = sqrt(ui * ui + vi * vi)
                    }
                }
            }
            initializedCount = n
        }
    }
    
    // Calculate wind speed and adjust level using logarithmic wind power law
    @inlinable static func windspeed(u: [Float], v: [Float], levelFrom: Float, levelTo: Float) -> [Float] {
        let factor = Self.scaleWindFactor(from: levelFrom, to: levelTo)
        let n = Swift.min(u.count, v.count)
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            u.withUnsafeBufferPointer { uPtr in
                v.withUnsafeBufferPointer { vPtr in
                    for i in 0..<n {
                        let ui = uPtr[i]
                        let vi = vPtr[i]
                        out[i] = sqrt(ui * ui + vi * vi) * factor
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Calculate wind direction in degrees
    // @inlinable static func windirection(u: Float, v: Float) -> Float {
    //    return atan2(u, v).radiansToDegrees + 180
    // }
    
    /// Calculate wind direction in degrees
    @inlinable static func windirectionFast(u: [Float], v: [Float]) -> [Float] {
        precondition(u.count == v.count, "Invalid array dimensions u\(u.count) \(v.count)")
        return [Float](unsafeUninitializedCapacity: u.count) { buffer, initializedCount in
            CHelper.windirectionFast(u.count, u, v, buffer.baseAddress)
            initializedCount += u.count
        }
    }

    @inlinable static func oppositeDirection(_ direction: Float) -> Float {
        return (direction + 180).truncatingRemainder(dividingBy: 360)
    }

    /// Calculate the direction a current is flowing towards from its vector components.
    @inlinable static func oceanCurrentDirection(u: [Float], v: [Float]) -> [Float] {
        var dir = windirectionFast(u: u, v: v)
        dir.withUnsafeMutableBufferPointer { buf in
            for i in 0..<buf.count {
                buf[i] = oppositeDirection(buf[i])
            }
        }
        return dir
    }
    
    /// Calculate evapotranspiration in mm per hour from latent heat flux in W/m². Missing latent heat flux stays NaN.
    @inlinable static func evapotranspiration(latentHeatFlux: Float) -> Float {
        return max(latentHeatFlux * -3600 / 2.5e6, 0)
    }
    
    /// Calculate surface pressure, corrected by temperature.
    static func surfacePressure(temperature: [Float], pressure: [Float], elevation: Float) -> [Float] {
        precondition(temperature.count == pressure.count)
        let elevation = elevation.isNaN ? 0 : elevation
        let n = temperature.count
        let hTerm = 0.0065 * elevation
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            temperature.withUnsafeBufferPointer { tPtr in
                pressure.withUnsafeBufferPointer { pPtr in
                    for i in 0..<n {
                        /// Sea level temperature in kelvin
                        let t0 = (tPtr[i] + 273.15) + hTerm
                        // https://physics.stackexchange.com/questions/14678/pressure-at-a-given-altitude
                        // exponent = (g*M/r*L) = (9.80665 * 0.0289644) / (8.31447 * 0.0065)
                        let factor = powf(1 - hTerm / t0, -5.25578129287)
                        out[i] = pPtr[i] / factor
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Calculate surface pressure, corrected by temperature.
    static func surfacePressure(temperature: Float, pressure: Float, elevation: Float) -> Float {
        let elevation = elevation.isNaN ? 0 : elevation
        /// Sea level temperature in kelvin
        let t0 = (temperature + 273.15 + 0.0065 * elevation)
        // https://physics.stackexchange.com/questions/14678/pressure-at-a-given-altitude
        // exponent = (g*M/r*L) = (9.80665 * 0.0289644) / (8.31447 * 0.0065)
        let factor = powf(1 - (0.0065 * elevation) / t0, -5.25578129287)
        return pressure / factor
    }
    
    /// Estimate elevation from sea and surface level pressure
    /// Psurf = Psea / ((1 - (0.0065 * h) / (t + 273.15 + 0.0065 * h))^ -5.25578129287)
    /// h = (153.846 (t (-(Psurf/Psea)^0.1902666690786014) - 273.15 (Psurf/Psea)^0.1902666690786014 + t + 273.15))/(Psurf/Psea)^0.1902666690786014
    static func elevation(sealevelPressure psea: Float, surfacePressure psurf: Float, temperature_2m t: Float) -> Float {
        let r = powf(psurf / psea, 0.1902666690786014)
        return (153.846 * (t * (-1 * r) - 273.15 * r + t + 273.15)) / r
    }
    
    /// Estimate elevation from sea and surface level pressure
    /// Psurf = Psea / ((1 - (0.0065 * h) / (t + 273.15 + 0.0065 * h))^ -5.25578129287)
    /// h = (153.846 (t (-(Psurf/Psea)^0.1902666690786014) - 273.15 (Psurf/Psea)^0.1902666690786014 + t + 273.15))/(Psurf/Psea)^0.1902666690786014
    static func elevation(sealevelPressure: [Float], surfacePressure: [Float], temperature_2m: [Float]) -> [Float] {
        return zip(sealevelPressure, zip(surfacePressure, temperature_2m)).map({ elevation(sealevelPressure: $0, surfacePressure: $1.0, temperature_2m: $1.1) })
    }
    
    /// Calculate wind component from speed and direction
    @inlinable static func uWind(speed: Float, directionDegree: Float) -> Float {
        return -1 * speed * sin(directionDegree.degreesToRadians)
    }
    
    /// Calculate wind component from speed and direction
    @inlinable static func vWind(speed: Float, directionDegree: Float) -> Float {
        return -1 * speed * cos(directionDegree.degreesToRadians)
    }
    
    /// Calculate mean sea level pressure, corrected by temperature.
    static func sealevelPressure(temperature: [Float], pressure: [Float], elevation: Float) -> [Float] {
        precondition(temperature.count == pressure.count)
        
        return zip(temperature, pressure).map { t, p -> Float in
            return p * Meteorology.sealevelPressureFactor(temperature: t, elevation: elevation)
        }
    }
    
    /// Calculate mean sea level pressure, corrected by temperature for an entire field
    static func sealevelPressureSpatial(temperature: [Float], pressure: [Float], elevation: [Float]) -> [Float] {
        return zip(elevation, zip(temperature, pressure)).map {
            let (elevation, (t, p)) = $0
            let e = elevation <= -999 ? 0 : elevation
            return p * Meteorology.sealevelPressureFactor(temperature: t, elevation: e)
        }
    }
    
    /// Calculate mean sea level pressure, corrected by temperature.
    static func sealevelPressure(temperature2m: Array2DFastTime, surfacePressure: Array2DFastTime, elevation: [Float]) -> [Float] {
        return zip(temperature2m.data, surfacePressure.data).enumerated().map { i, arg1 -> Float in
            let (t, p) = arg1
            let elevation = elevation[i / temperature2m.nTime]
            return p * Meteorology.sealevelPressureFactor(temperature: t, elevation: elevation)
        }
    }
    
    /// Calculate mean sea level pressure, corrected by temperature.
    @inlinable static func sealevelPressureFactor(temperature: Float, elevation: Float) -> Float {
        let t0 = (temperature + 273.15 + 0.0065 * elevation)
        // https://physics.stackexchange.com/questions/14678/pressure-at-a-given-altitude
        // exponent = (g*M/r*L) = (9.80665 * 0.0289644) / (8.31447 * 0.0065)
        let factor = powf(1 - (0.0065 * elevation) / t0, -5.25578129287)
        return factor
    }
    
    /// Critical relative humidity threshold for the Sundqvist et al. (1989) cloud cover scheme.
    /// See https://www.ecmwf.int/sites/default/files/elibrary/2005/16958-parametrization-cloud-cover.pdf
    /// https://agupubs.onlinelibrary.wiley.com/doi/10.1029/2018MS001400  chapter 3.1
    @inlinable static func relativeHumidityThreshold(pressureHPa: Float) -> Float {
        let a1: Float = 0.7
        let a2: Float = 0.9
        let a3: Float = 4.0
        let pressureSurface: Float = 1013.25
        return a1 + (a2 - a1) * expf(1 - powf(pressureSurface / pressureHPa, a3))
    }

    /// Cloud cover for a single relative humidity value given a precomputed `rhCrit` threshold.
    /// Keeping `rhCrit` as a caller-side constant lets the compiler inline and vectorise the
    /// arithmetic without any transcendental calls in the hot loop.
    @inlinable static func cloudCover(relativeHumidity rh: Float, rhCrit: Float) -> Float {
        return max(1 - sqrtf(max(1 - rh / 100, 0) / (1 - rhCrit)), 0) * 100
    }

    /// Element-wise max cloud cover over a group of (rh array, rhCrit) pairs.
    @inlinable static func cloudCoverFromRH(_ levels: [(rh: [Float], rhCrit: Float)]) -> [Float] {
        guard let first = levels.first else { return [] }
        let n = first.rh.count
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            for i in 0..<n {
                var maxCC: Float = 0
                for (rh, rhCrit) in levels {
                    let cc = cloudCover(relativeHumidity: rh[i], rhCrit: rhCrit)
                    if cc > maxCC { maxCC = cc }
                }
                out[i] = maxCC
            }
            initializedCount = n
        }
    }

    /// Calculate upper level clouds from relative humidity using Sundqvist et al. (1989).
    /// See https://www.ecmwf.int/sites/default/files/elibrary/2005/16958-parametrization-cloud-cover.pdf
    /// https://agupubs.onlinelibrary.wiley.com/doi/10.1029/2018MS001400  chapter 3.1
    @inlinable public static func relativeHumidityToCloudCover(relativeHumidity rh: Float, pressureHPa: Float) -> Float {
        return cloudCover(relativeHumidity: rh, rhCrit: relativeHumidityThreshold(pressureHPa: pressureHPa))
    }
    
    /// Estimate total cloudcover from low, mid and high cloud cover
    static func cloudCoverTotal(low: [Float], mid: [Float], high: [Float]) -> [Float] {
        precondition(low.count == mid.count)
        precondition(low.count == high.count)
        let n = low.count
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            low.withUnsafeBufferPointer { lPtr in
                mid.withUnsafeBufferPointer { mPtr in
                    high.withUnsafeBufferPointer { hPtr in
                        for i in 0..<n {
                            out[i] = min(lPtr[i] * 0.9 + mPtr[i] * 0.6 + hPtr[i] * 0.3, 100)
                        }
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Apparent temperature which combines the effects of humidity, solar radiation and wind on the feels-like temperature should be added. It is similar to the Wet-bulb globe temperature
    /// See https://github.com/open-meteo/open-meteo/issues/13
    /// Formular from https://calculator.academy/apparent-temperature-calculator/
    @inlinable static func apparentTemperature(temperature_2m: Float, relativehumidity_2m: Float, windspeed_10m: Float, shortwave_radiation: Float?) -> Float {
        let windspeed_2m = windspeed_10m * 0.75
        // humidity in hPa
        let e = relativehumidity_2m / 100.0 * 6.105 * exp( 17.27 * temperature_2m / ( 237.7 + temperature_2m ) )
        // Radition absorbed by body
        let Q = max(0, 0.1 * ((shortwave_radiation ?? 550) - 550.0))
        let AT = temperature_2m + 0.348 * e - 0.70 * windspeed_2m + 0.70 * (Q / (windspeed_2m + 10)) - 4.25
        return AT
    }
    
    /// Caclculate apparent temperature for an array
    @inlinable static func apparentTemperature(temperature_2m: [Float], relativehumidity_2m: [Float], windspeed_10m: [Float], shortwave_radiation: [Float]?) -> [Float] {
        precondition(temperature_2m.count == relativehumidity_2m.count)
        precondition(temperature_2m.count == windspeed_10m.count)
        if let shortwave_radiation {
            precondition(temperature_2m.count == shortwave_radiation.count)
        }
        let n = temperature_2m.count
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            temperature_2m.withUnsafeBufferPointer { tPtr in
                relativehumidity_2m.withUnsafeBufferPointer { rhPtr in
                    windspeed_10m.withUnsafeBufferPointer { wPtr in
                        if let shortwave_radiation {
                            shortwave_radiation.withUnsafeBufferPointer { rPtr in
                                for i in 0..<n {
                                    out[i] = Self.apparentTemperature(temperature_2m: tPtr[i], relativehumidity_2m: rhPtr[i], windspeed_10m: wPtr[i], shortwave_radiation: rPtr[i])
                                }
                            }
                        } else {
                            for i in 0..<n {
                                out[i] = Self.apparentTemperature(temperature_2m: tPtr[i], relativehumidity_2m: rhPtr[i], windspeed_10m: wPtr[i], shortwave_radiation: nil)
                            }
                        }
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Calculate vapor pressure deficit from temperature and dewpoint in celesius. Returns kiloPascal (kPa)
    @inlinable public static func vaporPressureDeficit(temperature2mCelsius: Float, dewpointCelsius: Float) -> Float {
        /// saturation vapor pressure at air temperature Thr. (kPa)
        let esat = 0.6108 * exp((17.27 * temperature2mCelsius) / (temperature2mCelsius + 237.3))
        
        /// actual vapour pressure [kPa]
        let ea = 0.6108 * exp((17.27 * dewpointCelsius) / (dewpointCelsius + 237.3))
        
        /// just in case dewpoint is larger than temperature
        return max(esat - ea, 0)
    }

    @inlinable public static func vaporPressureDeficit(temperature2mCelsius: [Float], dewpointCelsius: [Float]) -> [Float] {
        let n = Swift.min(temperature2mCelsius.count, dewpointCelsius.count)
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            temperature2mCelsius.withUnsafeBufferPointer { tPtr in
                dewpointCelsius.withUnsafeBufferPointer { dPtr in
                    for i in 0..<n {
                        out[i] = vaporPressureDeficit(temperature2mCelsius: tPtr[i], dewpointCelsius: dPtr[i])
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Factor that need to be applied to scale wind from one level to another. Only valid for altitude below 100 meters.
    /// http://www.fao.org/3/x0490e/x0490e07.htm
    public static func scaleWindFactor(from: Float, to: Float) -> Float {
        let factorFrom = 4.87 / (log(67.8 * from - 5.42))
        let factorTo = 4.87 / (log(67.8 * to - 5.42))
        return factorFrom / factorTo
    }
    
    /// Calculate relative humidity from temperature and dewpoint
    /// See https://www.omnicalculator.com/physics/relative-humidity
    @inlinable public static func relativeHumidity(temperature: Float, dewpoint: Float) -> Float {
        let β = Float(17.625)
        let λ = Float(243.04)
        return max(min(100 * exp((β * dewpoint) / (λ + dewpoint)) / exp((β * temperature) / (λ + temperature)), 100), 0)
    }

    @inlinable public static func relativeHumidity(temperature: [Float], dewpoint: [Float]) -> [Float] {
        let n = Swift.min(temperature.count, dewpoint.count)
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            temperature.withUnsafeBufferPointer { tPtr in
                dewpoint.withUnsafeBufferPointer { dPtr in
                    for i in 0..<n {
                        out[i] = relativeHumidity(temperature: tPtr[i], dewpoint: dPtr[i])
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Calculate relative dewpoint from humidity and temperature
    /// See https://www.omnicalculator.com/physics/relative-humidity
    @inlinable public static func dewpoint(temperature: Float, relativeHumidity: Float) -> Float {
        let β = Float(17.625)
        let λ = Float(243.04)
        let rh = relativeHumidity == 0 ? Float(1) : relativeHumidity
        let logRh = log(rh / 100)
        let tempTerm = (β * temperature) / (λ + temperature)
        return λ * (logRh + tempTerm) / (β - logRh - tempTerm)
    }

    /// Calculate dewpoint from temperature and relative humidity arrays without zip/map or duplicate log
    @inlinable public static func dewpoint(temperature: [Float], relativeHumidity: [Float]) -> [Float] {
        let β = Float(17.625)
        let λ = Float(243.04)
        let n = Swift.min(temperature.count, relativeHumidity.count)
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            temperature.withUnsafeBufferPointer { tPtr in
                relativeHumidity.withUnsafeBufferPointer { rhPtr in
                    for i in 0..<n {
                        let t = tPtr[i]
                        let rhRaw = rhPtr[i]
                        let rh = rhRaw == 0 ? Float(1) : rhRaw
                        let logRh = log(rh / 100)
                        let tempTerm = (β * t) / (λ + t)
                        out[i] = λ * (logRh + tempTerm) / (β - logRh - tempTerm)
                    }
                }
            }
            initializedCount = n
        }
    }
    
    /// Calculate relative humidity. All variables should be on the same level
    /// https://cran.r-project.org/web/packages/humidity/vignettes/humidity-measures.html
    /// humudity in g/kg, temperature in celsius, pressure in hPa
    public static func specificToRelativeHumidity(specificHumidity: [Float], temperature: [Float], pressure: [Float]) -> [Float] {
        return zip(temperature, zip(specificHumidity, pressure)).map {
            let (temp, (qair, press)) = $0
            return Self.specificToRelativeHumidity(specificHumidity: qair, temperature: temp, pressure: press)
        }
    }
    
    /// Calculate relative humidity. All variables should be on the same level
    /// https://cran.r-project.org/web/packages/humidity/vignettes/humidity-measures.html
    /// humudity in g/kg, temperature in celsius, pressure in hPa
    public static func specificToRelativeHumidity(specificHumidity: [Float], temperature: [Float], pressure: Float) -> [Float] {
        return zip(temperature, specificHumidity).map {
            let (temp, qair) = $0
            return Self.specificToRelativeHumidity(specificHumidity: qair, temperature: temp, pressure: pressure)
        }
    }
    
    /// Calculate relative humidity using IFS saturation vapour pressure.
    /// Accounts for saturation pressure over ice. This is critical to use RH for upper level cloud cover fraction.
    /// Uses ECMWF-like mixed phase transition between -23°C and 0°C
    /// All variables must be on the same level.
    /// humudity in g/kg, temperature in celsius, pressure in hPa
    @inlinable public static func specificToRelativeHumidity(
        specificHumidity q_gPerKg: Float,
        temperature T_C: Float,
        pressure p_hPa: Float
    ) -> Float {
        /// Temperature at liquid water. Triple point. 0.01°C. ECMWF IFS since Cy45r1
        let T0: Float = 273.16
        /// Temperature for for end mixed freezing phase at -23C
        let Tice: Float = 250.16
        
        // Convert units
        let q = q_gPerKg / 1000.0       // g/kg -> kg/kg
        let T = T_C + 273.15            // °C -> K
        let p = p_hPa * 100.0           // hPa -> Pa
        
        // Vapor pressure from specific humidity (Pa)
        let e = (q * p) / (0.622 + 0.378 * q)
        
        // IFS saturation over ice (Pa).
        // https://earthkit-meteo.readthedocs.io/en/stable/autoapi/earthkit/meteo/thermo/saturation_vapour_pressure.html
        let esi = 611.21 * exp(22.587 * (T - T0) / (T + 0.7))
        
        // IFS saturation over liquid water (Pa).
        let esw = 611.21 * exp(17.502 * (T - T0) / (T - 32.19))
        
        /// Temperature-based liquid or ice fraction. 0 = ice, 1 = liquid
        let fLiquid: Float
        if T <= Tice {
            fLiquid = 0.0
        } else if T >= T0 {
            fLiquid = 1.0
        } else {
            fLiquid = pow((T-Tice)/(T0-Tice), 2)
        }

        // Effective saturation vapor pressure
        let es = fLiquid * esw + (1.0 - fLiquid) * esi
        
        // Relative humidity (%)
        let rh = min(max(100.0 * Float(e / es), 0), 100)
        
        return rh
    }

    /// Wetbulb temperature Stull's Approximation
    /// See https://www.omnicalculator.com/physics/wet-bulb
    public static func wetBulbTemperature(temperature t: Float, relativeHumidity rh: Float) -> Float {
        let twet = t * atan(0.151977 * sqrt(rh + 8.313659))
        + atan(t + rh) - atan(rh - 1.676331)
        + 0.00391838 * pow(rh, 3 / 2) * atan(0.023101 * rh)
        - 4.686035
        return min(twet, t)
    }

    /// Convert pressure vertical velocity `omega` (Pa/s) to geometric vertical velocity `w` (m/s)
    /// See https://www.ncl.ucar.edu/Document/Functions/Contributed/omega_to_w.shtml
    /// Temperature in Celsius
    /// PressureLevel in hPa e.g. 1000
    public static func verticalVelocityPressureToGeometric(omega: [Float], temperature: [Float], pressureLevel: Float) -> [Float] {
        let p = pressureLevel * 100
        let rgas: Float = 287.058 // J/(kg-K) => m2/(s2 K)
        let g: Float    = 9.80665            // m/s2
        let n = Swift.min(omega.count, temperature.count)
        return [Float](unsafeUninitializedCapacity: n) { out, initializedCount in
            omega.withUnsafeBufferPointer { oPtr in
                temperature.withUnsafeBufferPointer { tPtr in
                    for i in 0..<n {
                        let t = tPtr[i] + 273.15
                        let rho = p / (rgas * t)
                        out[i] = -oPtr[i] / (rho * g)
                    }
                }
            }
            initializedCount = n
        }
    }

    /// Approximate altitude in meters from pressure level in hPa
    @inlinable static func altitudeAboveSeaLevelMeters(pressureLevelHpA: Float) -> Float {
        return -1 / 2.25577 * 10e4 * (powf(pressureLevelHpA / 1013.25, 1 / 5.25588) - 1)
    }

    /// Approximate pressure level from altitude
    @inlinable static func pressureLevelHpA(altitudeAboveSeaLevelMeters: Float) -> Float {
        return 1013.25 * powf(1 - 2.25577 * 10e-6 * altitudeAboveSeaLevelMeters, 5.25588)
    }

    /// Calculate moist air density in kg/m³
    /// Uses the partial pressure approach: ρ = ρ_dry + ρ_vapour
    /// - Parameters:
    ///   - temperature: Temperature in Celsius
    ///   - relativeHumidity: Relative humidity in percent (0–100)
    ///   - pressure: Surface pressure in hPa
    /// - Returns: Air density in kg/m³
    @inlinable public static func airDensity(temperature: Float, relativeHumidity: Float, pressure: Float) -> Float {
        let T = temperature + 273.15  // °C -> K
        let p = pressure * 100        // hPa -> Pa

        // Saturation vapour pressure (Pa), same formula used elsewhere in this file
        let esat = 6.105 * exp(17.27 * temperature / (237.7 + temperature)) * 100
        // Actual vapour pressure (Pa)
        let e = (relativeHumidity / 100) * esat
        // Partial pressure of dry air (Pa)
        let pd = p - e

        let Rd: Float = 287.058  // J/(kg·K) specific gas constant for dry air
        let Rv: Float = 461.495  // J/(kg·K) specific gas constant for water vapour

        return (pd / (Rd * T)) + (e / (Rv * T))
    }
}
