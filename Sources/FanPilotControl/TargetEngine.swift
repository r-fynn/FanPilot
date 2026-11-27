import Foundation
import FanPilotKit

/// Target mode: a PI controller that finds the least fan speed holding the hot set (hottest CPU,
/// GPU or SoC die sensor, `TemperatureInputs.emergencyTemperature`) at the target temperature.
/// That value is judged like the helper's failsafe judges it: raw hotspot keys count
/// `HotSetRules.rawHotspotOffsetC` lower, so Target regulates the real (filtered) die temperature
/// rather than chasing hotspot spikes 6-22 C above it; hence `Policy.targetTempRange` 70...100.
///
/// The proportional part reacts at once to a temperature above the target; the integral part
/// slowly settles on the speed the current load needs, then holds it. Below the target both parts
/// drain to 0%, which the follower treats as "no demand" and hands the fans back to the system.
/// The integral only advances on a new sensor sample (like the curve smoothing) and stops growing
/// while the output is saturated, so a long stay at 0% or 100% does not wind it up.
public struct TargetEngine: Equatable, Sendable {
    /// Default gains (see `TargetSettings`); the engine uses the settings passed to `evaluate`.
    /// Percent of the fan range per degree above the target.
    public static let proportionalGain: Double = TargetSettings().proportionalGain
    /// Percent per degree-second above the target.
    public static let integralGain: Double = TargetSettings().integralGain
    /// A longer gap between samples (sleep, a stalled poll) counts as this many seconds.
    public static let maxStepSeconds: TimeInterval = 5
    /// Moving-average factor on the input (as the curve's default): the hottest sensor jitters by
    /// 1-2 C between reads, which the proportional gain would otherwise turn into fan hunting.
    public static let emaAlpha: Double = TargetSettings().emaAlpha

    public private(set) var integral: Double = 0
    public private(set) var percent: Double?
    public private(set) var smoothedTempC: Double?
    private var lastSampleAt: TimeInterval?

    /// The hot set missing this long while other sensors still report resets the engine (no
    /// output): its input is lost, and `FanController` hands the fans back instead of holding a
    /// stale speed. Mirrors `CurveEngine.staleAfterSeconds`.
    public static let staleAfterSeconds: TimeInterval = 10

    public init() {}

    public mutating func reset() {
        self = TargetEngine()
    }

    /// Percent to demand (0...100), or nil until a temperature has been seen and again once the
    /// hot set has been unreadable for `staleAfterSeconds` while other sensors report. With every
    /// sensor dark the last output is held (changing the gains never resets the integrator);
    /// `FanController` releases the fans after its blind timeout.
    public mutating func evaluate(targetC: Double, settings rawSettings: TargetSettings = TargetSettings(),
                          temps: TemperatureInputs, maxPercent: Double = 100) -> Double? {
        let ceiling = maxPercent.isNaN ? 100 : Swift.min(Swift.max(maxPercent, 0), 100)
        let settings = rawSettings.normalized()
        if temps.emergencyTemperature == nil, temps.hasData, let seen = lastSampleAt,
           temps.sampledAt - seen >= Self.staleAfterSeconds {
            reset()
            return nil
        }
        guard let temp = temps.emergencyTemperature, lastSampleAt != temps.sampledAt else { return percent }
        let dt = lastSampleAt.map { Swift.min(Swift.max(temps.sampledAt - $0, 0), Self.maxStepSeconds) } ?? 0
        lastSampleAt = temps.sampledAt
        let smoothed = smoothedTempC.map { $0 + settings.emaAlpha * (temp - $0) } ?? temp
        smoothedTempC = smoothed

        let error = smoothed - targetC
        let p = settings.proportionalGain * error
        // Anti-windup: no more integral while the output is already pinned at the ceiling (`maxPercent`, normally 100%) and still too hot.
        // Below the target it always drains (clamped at 0), so the fans come back down.
        if !(p + integral >= ceiling && error > 0) {
            integral = Swift.min(Swift.max(integral + settings.integralGain * error * dt, 0), 100)
        }

        let out = Swift.min(Swift.max(p + integral, 0), ceiling)
        percent = out
        return out
    }
}
