import Foundation
import FanPilotKit

/// Battery-aware cooling: a warm battery asks for fan speed even when the CPU is cool.
/// Pure and stateless; `FanController` combines the result with the mode's own demand (maximum).
public enum BatteryDemand {
    /// Percent to demand for `batteryC`, or nil for "nothing": disabled, no usable reading, or at
    /// or below `startC`. Linear from 0% at `startC` to `maxPercent` at `fullC`, flat above.
    public static func percent(batteryC: Double?, settings rawSettings: BatterySettings) -> Double? {
        let settings = rawSettings.normalized()
        guard settings.enabled, let temp = batteryC, temp.isFinite, temp > settings.startC else { return nil }
        let fraction = Swift.min((temp - settings.startC) / (settings.fullC - settings.startC), 1)
        let percent = settings.maxPercent * fraction
        return percent > 0 ? percent : nil
    }
}
