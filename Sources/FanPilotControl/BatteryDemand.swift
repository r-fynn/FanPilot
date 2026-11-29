import Foundation
import FanPilotKit

/// Battery-aware cooling: a warm battery asks for fan speed even when the CPU is cool.
/// `FanController` combines the result with the mode's own demand (maximum).
public enum BatteryDemand {
    /// Percent to demand for `batteryC`, or nil for "nothing": disabled, no usable reading, or at
    /// or below `startC`. Linear from 0% at `startC` to `maxPercent` at `fullC`, flat above. The
    /// temperature judged is `batteryC + max(slope, 0) * lookaheadSeconds`: a falling trend never
    /// lowers it below the reading.
    public static func percent(batteryC: Double?, slopeCPerS: Double? = nil,
                               settings rawSettings: BatterySettings) -> Double? {
        let settings = rawSettings.normalized()
        guard settings.enabled, let reading = batteryC, reading.isFinite else { return nil }
        let rise = (slopeCPerS.map { $0.isFinite ? Swift.max($0, 0) : 0 } ?? 0) * settings.lookaheadSeconds
        let temp = reading + rise
        guard temp > settings.startC else { return nil }
        let fraction = Swift.min((temp - settings.startC) / (settings.fullC - settings.startC), 1)
        let percent = settings.maxPercent * fraction
        return percent > 0 ? percent : nil
    }
}

/// How fast the battery temperature is changing, in C per second, from the gap between a fast and a
/// slow exponential average: on a steady ramp of slope `s` an average with time constant `tau`
/// lags by `s * tau`, so `(fast - slow) / (slowTau - fastTau)` is the slope, smoothed over minutes
/// and immune to the sensor's 0.1 C steps. Advances once per new sensor sample.
public struct BatteryTrend: Equatable, Sendable {
    public static let fastTauS: Double = 20
    /// A longer gap between samples (sleep, a stalled poll) counts as this many seconds.
    public static let maxStepSeconds: TimeInterval = 30

    public private(set) var fastC: Double?
    public private(set) var slowC: Double?
    private var lastSampleAt: TimeInterval?
    private var slowTauS: Double = BatterySettings.defaultTrendTauS

    public init() {}

    public mutating func reset() { self = BatteryTrend() }

    /// Feeds one reading (nil: none this sample) and returns the current slope estimate.
    public mutating func update(batteryC: Double?, sampledAt: TimeInterval, settings: BatterySettings) -> Double? {
        let tau = settings.normalized().trendTauS
        guard let reading = batteryC, reading.isFinite else { return slope }
        if tau != slowTauS {
            // A new time constant makes the old averages meaningless; start over.
            self = BatteryTrend()
            slowTauS = tau
        }
        guard let fast = fastC, let slow = slowC, let last = lastSampleAt else {
            fastC = reading
            slowC = reading
            lastSampleAt = sampledAt
            return slope
        }
        let dt = Swift.min(sampledAt - last, Self.maxStepSeconds)
        guard dt > 0 else { return slope }
        lastSampleAt = sampledAt
        fastC = fast + (1 - exp(-dt / Self.fastTauS)) * (reading - fast)
        slowC = slow + (1 - exp(-dt / slowTauS)) * (reading - slow)
        return slope
    }

    public var slope: Double? {
        guard let fastC, let slowC, slowTauS > Self.fastTauS else { return nil }
        return (fastC - slowC) / (slowTauS - Self.fastTauS)
    }
}
