import Foundation
import FanPilotKit

/// Power feedforward: anticipates heat from a rise in SoC power.
///
/// Two exponential averages of the power are kept, a fast and a slow one. The demand is
/// proportional to how far the fast one is above the slow one (beyond a deadband), so it reacts to
/// power rising faster than the slow average (a workload starting) and fades as the slow average
/// catches up, by which time temperatures have risen and the mode's own demand takes over. It
/// never acts on steady power.
public struct FeedforwardEngine: Equatable, Sendable {
    /// A longer gap between samples (sleep, a stalled poll) counts as this many seconds.
    public static let maxStepSeconds: TimeInterval = 10

    public private(set) var fastW: Double?
    public private(set) var slowW: Double?
    private var lastAt: TimeInterval?
    private var output: Double?

    public init() {}

    public mutating func reset() {
        self = FeedforwardEngine()
    }

    /// Percent to demand (0...100), or nil for "nothing". The first sample only seeds the averages.
    public mutating func evaluate(powerW: Double?, settings rawSettings: FeedforwardSettings,
                                  now: TimeInterval) -> Double? {
        let settings = rawSettings.normalized()
        guard settings.enabled, let power = powerW, power.isFinite, power >= 0 else {
            reset()
            return nil
        }
        guard let fast = fastW, let slow = slowW, let last = lastAt else {
            fastW = power
            slowW = power
            lastAt = now
            output = nil
            return nil
        }
        let dt = now - last
        if dt <= 0 { return output }
        let step = Swift.min(dt, Self.maxStepSeconds)
        let newFast = fast + (1 - exp(-step / settings.fastTauS)) * (power - fast)
        let newSlow = slow + (1 - exp(-step / settings.slowTauS)) * (power - slow)
        fastW = newFast
        slowW = newSlow
        lastAt = now

        let demand = Swift.min(Swift.max((newFast - newSlow - settings.deadbandW) * settings.percentPerWatt, 0),
                               settings.maxPercent)
        output = demand > 0 ? demand : nil
        return output
    }
}
