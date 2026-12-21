import Foundation

@inline(__always)
private func steppedCount(_ time: TimerangeDt) -> Int {
    let span = time.range.upperBound.timeIntervalSince1970 - time.range.lowerBound.timeIntervalSince1970
    let dt = time.dtSeconds
    guard span > 0, dt > 0 else { return 0 }
    return (span + dt - 1) / dt
}

extension Array where Element == Float {
    /// bounds: Apply min and max after interpolation
    func interpolate(type: ReaderInterpolation, timeOld: TimerangeDt, timeNew: TimerangeDt, latitude: Float, longitude: Float, scalefactor: Float) -> [Float] {
        switch type {
        case .linear:
            return interpolateLinear(timeOld: timeOld, timeNew: timeNew, scalefactor: scalefactor)
        case .linearDegrees:
            return interpolateLinearDegrees(timeOld: timeOld, timeNew: timeNew, scalefactor: scalefactor)
        case .hermite(let bounds):
            return interpolateHermite(timeOld: timeOld, timeNew: timeNew, scalefactor: scalefactor, bounds: bounds)
        case .solar_backwards_averaged, .solar_backwards_missing_not_averaged:
            return interpolateSolarBackwards(timeOld: timeOld, timeNew: timeNew, latitude: latitude, longitude: longitude, scalefactor: scalefactor)
        case .backwards_sum:
            return backwardsSum(timeOld: timeOld, timeNew: timeNew)
        case .backwards, .backwards_max:
            return backwards(timeOld: timeOld, timeNew: timeNew, scalefactor: scalefactor)
        }
    }

    func interpolateSolarBackwards(timeOld timeLow: TimerangeDt, timeNew time: TimerangeDt, latitude: Float, longitude: Float, scalefactor: Float) -> [Float] {
        /// Like regular hermite, but interpolated via clearsky index kt derived with solar factor
        let position = RegularGrid(nx: 1, ny: 1, latMin: latitude, lonMin: longitude, dx: 1, dy: 1)
        let solarLow = Zensun.calculateRadiationBackwardsAveraged(grid: position, locationRange: 0..<1, timerange: timeLow).data
        let solar = Zensun.calculateRadiationBackwardsAveraged(grid: position, locationRange: 0..<1, timerange: time).data

        let dt = time.dtSeconds
        let dtOld = timeLow.dtSeconds
        let tStart = timeLow.range.lowerBound.timeIntervalSince1970
        let shift = dtOld - dt - dtOld / 2 + dt / 2
        let count = steppedCount(time)
        let maxIdx = self.count - 1
        
        /// Make sure solar radiation does not exceed 95% extraterrestrial radiation.
        let radLimit = Zensun.solarConstant * 0.95

        /// At low solar inclination angles (less than 5 watts), reuse clearness factors from other timesteps
        let radMinium = 5 / Zensun.solarConstant

        return [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
            self.withUnsafeBufferPointer { src in
                solarLow.withUnsafeBufferPointer { solLowPtr in
                    solar.withUnsafeBufferPointer { solPtr in
                        var tSec = time.range.lowerBound.timeIntervalSince1970
                        for i in 0..<count {
                            // time need to be shifted by dtOld/2 because those are averages over time
                            let (index, fraction) = (tSec - tStart + shift).moduloFraction(dtOld)
                            tSec += dt
                            if index < 0 {
                                out[i] = .nan
                                continue
                            }

                            let indexB = Swift.max(index, 0)
                            let indexA = Swift.max(index - 1, 0)
                            let indexC = Swift.min(index + 1, maxIdx)
                            let indexD = Swift.min(index + 2, maxIdx)

                            let B = src[indexB]
                            if B.isNaN {
                                out[i] = .nan
                                continue
                            }
                            let solI = solPtr[i]
                            if solI == 0 {
                                out[i] = 0 // Night
                                continue
                            }

                            let A = src[indexA]
                            let C = src[indexC]
                            let D = src[indexD]

                            let solA = solLowPtr[indexA]
                            let solB = solLowPtr[indexB]
                            let solC = solLowPtr[indexC]
                            let solD = solLowPtr[indexD]

                            var ktA = solA <= radMinium ? .nan : Swift.min(A / solA, radLimit)
                            var ktB = solB <= radMinium ? .nan : Swift.min(B / solB, radLimit)
                            var ktC = solC <= radMinium ? .nan : Swift.min(C / solC, radLimit)
                            var ktD = solD <= radMinium ? .nan : Swift.min(D / solD, radLimit)

                            if ktA.isNaN {
                                ktA = !ktB.isNaN ? ktB : !ktC.isNaN ? ktC : ktD
                            }
                            if ktB.isNaN {
                                ktB = !ktA.isNaN ? ktA : !ktC.isNaN ? ktC : ktD
                            }
                            if ktC.isNaN {
                                ktC = !ktB.isNaN ? ktB : !ktD.isNaN ? ktD : ktA
                            }
                            if ktD.isNaN {
                                ktD = !ktC.isNaN ? ktC : !ktB.isNaN ? ktB : ktA
                            }

                            let a = -ktA / 2.0 + (3.0 * ktB) / 2.0 - (3.0 * ktC) / 2.0 + ktD / 2.0
                            let b = ktA - (5.0 * ktB) / 2.0 + 2.0 * ktC - ktD / 2.0
                            let c = -ktA / 2.0 + ktC / 2.0
                            let d = ktB
                            let h = (a * fraction * fraction * fraction + b * fraction * fraction + c * fraction + d) * solI
                            if h < 0 && B >= 0 && C >= 0 {
                                /// Derivatives may trigger negative radiation, if values drop to fast. Fallback to linear interpolation
                                let linear = (ktB * (1 - fraction) + ktC * fraction) * solI
                                out[i] = roundf(linear * scalefactor) / scalefactor
                                continue
                            }
                            /// adjust it to scalefactor, otherwise interpolated values show more level of detail
                            out[i] = roundf(h * scalefactor) / scalefactor
                        }
                    }
                }
            }
            initializedCount = count
        }
    }

    /// Spread each accumulation over the shorter steps preceding and ending at its timestamp.
    /// Keep fractional amounts so summing the steps recovers the original total and
    /// subtracting snowfall from precipitation does not turn rounding differences into rain.
    func backwardsSum(timeOld timeLow: TimerangeDt, timeNew time: TimerangeDt) -> [Float] {
        let dt = time.dtSeconds
        let dtOld = timeLow.dtSeconds
        let baseIdx = timeLow.range.lowerBound.timeIntervalSince1970 / dtOld
        let maxIdx = self.count - 1
        let multiply = Float(dt) / Float(dtOld)
        let count = steppedCount(time)
        return [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
            self.withUnsafeBufferPointer { src in
                var tSec = time.range.lowerBound.timeIntervalSince1970
                for i in 0..<count {
                    /// Take the next array element, except it it is the same timestamp
                    let index = Swift.min((tSec - dt) / dtOld + 1 - baseIdx, maxIdx)
                    out[i] = src[index] * multiply
                    tSec += dt
                }
            }
            initializedCount = count
        }
    }

    func backwards(timeOld timeLow: TimerangeDt, timeNew time: TimerangeDt, scalefactor: Float) -> [Float] {
        let dt = time.dtSeconds
        let dtOld = timeLow.dtSeconds
        let baseIdx = timeLow.range.lowerBound.timeIntervalSince1970 / dtOld
        let maxIdx = self.count - 1
        let count = steppedCount(time)
        return [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
            self.withUnsafeBufferPointer { src in
                var tSec = time.range.lowerBound.timeIntervalSince1970
                for i in 0..<count {
                    /// Take the next array element, except it it is the same timestamp
                    let index = Swift.min((tSec - dt) / dtOld + 1 - baseIdx, maxIdx)
                    /// adjust it to scalefactor, otherwise interpolated values show more level of detail
                    out[i] = roundf(src[index] * scalefactor) / scalefactor
                    tSec += dt
                }
            }
            initializedCount = count
        }
    }

    /// Interpolate degree values from 0-360°
    func interpolateLinearDegrees(timeOld timeLow: TimerangeDt, timeNew time: TimerangeDt, scalefactor: Float) -> [Float] {
        let dt = time.dtSeconds
        let dtOld = timeLow.dtSeconds
        let dtOldF = Float(dtOld)
        let baseIdx = timeLow.range.lowerBound.timeIntervalSince1970 / dtOld
        let srcCount = self.count
        let count = steppedCount(time)
        return [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
            self.withUnsafeBufferPointer { src in
                var tSec = time.range.lowerBound.timeIntervalSince1970
                for i in 0..<count {
                    let index = tSec / dtOld - baseIdx
                    let fraction = Float(tSec % dtOld) / dtOldF
                    let A = src[index]
                    let B = index + 1 >= srcCount ? A : src[index + 1]
                    let A2 = (abs(B - A) > 180 && A < B) ? A + 360 : A
                    let B2 = (abs(B - A) > 180 && A > B) ? B + 360 : B
                    let h = A2 * (1 - fraction) + B2 * fraction
                    let h2 = h.truncatingRemainder(dividingBy: 360)
                    /// adjust it to scalefactor, otherwise interpolated values show more level of detail
                    out[i] = roundf(h2 * scalefactor) / scalefactor
                    tSec += dt
                }
            }
            initializedCount = count
        }
    }

    func interpolateLinear(timeOld timeLow: TimerangeDt, timeNew time: TimerangeDt, scalefactor: Float) -> [Float] {
        let dt = time.dtSeconds
        let dtOld = timeLow.dtSeconds
        let dtOldF = Float(dtOld)
        let baseIdx = timeLow.range.lowerBound.timeIntervalSince1970 / dtOld
        let srcCount = self.count
        let count = steppedCount(time)
        return [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
            self.withUnsafeBufferPointer { src in
                var tSec = time.range.lowerBound.timeIntervalSince1970
                for i in 0..<count {
                    let index = tSec / dtOld - baseIdx
                    let fraction = Float(tSec % dtOld) / dtOldF
                    let A = src[index]
                    let B = index + 1 >= srcCount ? A : src[index + 1]
                    let h = A * (1 - fraction) + B * fraction
                    /// adjust it to scalefactor, otherwise interpolated values show more level of detail
                    out[i] = roundf(h * scalefactor) / scalefactor
                    tSec += dt
                }
            }
            initializedCount = count
        }
    }

    func interpolateHermite(timeOld timeLow: TimerangeDt, timeNew time: TimerangeDt, scalefactor: Float, bounds: ClosedRange<Float>?) -> [Float] {
        let dt = time.dtSeconds
        let dtOld = timeLow.dtSeconds
        let dtOldF = Float(dtOld)
        let baseIdx = timeLow.range.lowerBound.timeIntervalSince1970 / dtOld
        let srcCount = self.count
        let count = steppedCount(time)
        return [Float](unsafeUninitializedCapacity: count) { out, initializedCount in
            self.withUnsafeBufferPointer { src in
                var tSec = time.range.lowerBound.timeIntervalSince1970
                for i in 0..<count {
                    let index = tSec / dtOld - baseIdx
                    let fraction = Float(tSec % dtOld) / dtOldF

                    let B = src[index]
                    let A = index - 1 < 0 ? B : src[index - 1].isNaN ? B : src[index - 1]
                    let C = index + 1 >= srcCount ? B : src[index + 1].isNaN ? B : src[index + 1]
                    let D = index + 2 >= srcCount ? C : src[index + 2].isNaN ? B : src[index + 2]
                    let a = -A / 2.0 + (3.0 * B) / 2.0 - (3.0 * C) / 2.0 + D / 2.0
                    let b = A - (5.0 * B) / 2.0 + 2.0 * C - D / 2.0
                    let c = -A / 2.0 + C / 2.0
                    let d = B
                    let h = a * fraction * fraction * fraction + b * fraction * fraction + c * fraction + d
                    /// adjust it to scalefactor, otherwise interpolated values show more level of detail
                    let hScaled = roundf(h * scalefactor) / scalefactor
                    if let bounds = bounds {
                        out[i] = Swift.min(Swift.max(hScaled, bounds.lowerBound), bounds.upperBound)
                    } else {
                        out[i] = hScaled
                    }
                    tSec += dt
                }
            }
            initializedCount = count
        }
    }
}
