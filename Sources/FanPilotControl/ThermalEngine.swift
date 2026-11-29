import Foundation
import FanPilotKit

/// One evaluation of the thermal term.
public struct ThermalOutput: Equatable, Sendable {
    /// Baseline plus trim (0 < p <= 100), or nil for "nothing" (disabled, no power reading, or the
    /// sum is at or below 0).
    public var percent: Double?
    /// Baseline plus trim clamped to 0...100, also when it is 0 (for the anti-windup bookkeeping).
    public var candidate: Double?
    public var baselinePercent: Double?
    public var trimPercent: Double = 0
    /// Smoothed SoC power the baseline was read at.
    public var averageW: Double?
    /// The chip temperature the trim is steering (smoothed, with the fall hysteresis applied).
    public var tempC: Double?
    /// The chip is at or above `dangerC` and still rising: full speed now.
    public var danger = false

    public init() {}
}

/// Which way the trim's integral may move this tick. `FanController` works this out from the
/// previous tick's combination: no movement while another term decides the fan, and none further
/// into a saturated output (the combined demand at 0 % or at the ceiling).
public struct IntegralGate: Equatable, Sendable {
    public var up: Bool
    public var down: Bool

    public init(up: Bool = true, down: Bool = true) {
        self.up = up
        self.down = down
    }

    public static let open = IntegralGate()
    public static let frozen = IntegralGate(up: false, down: false)
}

/// Smart Cooling's thermal term (`PowerFloorSettings`): a fan speed from sustained SoC power, trimmed
/// by a bounded PI on the chip's `highest` temperature, plus the danger snap. Pure apart from its own
/// averages; time is injected.
///
/// - Power is averaged with time constant `tauS` (every call). The baseline reads that average on
///   the points (0 below the first point, flat above the last), so a short blip barely moves it.
/// - The trim advances only on a new sensor sample. Its input is an exponential average of
///   `highest`; it follows a rise at once and a fall only once the average is `fallHysteresisC`
///   below the level it last settled on. P is immediate, I is clamped to the trim bounds and only
///   moves in the directions the `IntegralGate` allows.
/// - Danger: the smoothed temperature at or above `dangerC` with a least-squares slope over the last
///   `dangerWindowSeconds` of smoothed samples above `dangerMinSlopeCPerS`.
public struct ThermalEngine: Equatable, Sendable {
    /// A longer gap between power samples (sleep, a stalled poll) counts as this many seconds.
    public static let maxPowerStepSeconds: TimeInterval = 10
    /// A longer gap between temperature samples counts as this many seconds for the integral.
    public static let maxIntegralStepSeconds: TimeInterval = 5
    /// `highest` missing this long (while power is known) drops the trim and its integral.
    public static let staleAfterSeconds: TimeInterval = 10

    public private(set) var averageW: Double?
    private var lastPowerAt: TimeInterval?
    public private(set) var smoothedC: Double?
    /// The smoothed temperature after the fall hysteresis.
    public private(set) var trimC: Double?
    public private(set) var integral: Double = 0
    private var lastSampleAt: TimeInterval?
    private var lastTrim: Double = 0
    private var history: [Sample] = []

    private struct Sample: Equatable, Sendable {
        var t: TimeInterval
        var c: Double
    }

    public init() {}

    public mutating func reset() {
        self = ThermalEngine()
    }

    public mutating func evaluate(powerW: Double?, highestC: Double?, sampledAt: TimeInterval,
                                  settings rawSettings: PowerFloorSettings, now: TimeInterval,
                                  gate: IntegralGate = .open) -> ThermalOutput {
        let s = rawSettings.normalized()
        guard s.enabled, let powerW, powerW.isFinite, powerW >= 0 else {
            reset()
            return ThermalOutput()
        }
        if let avg = averageW, let last = lastPowerAt {
            let dt = now - last
            if dt > 0 {
                averageW = avg + (1 - exp(-Swift.min(dt, Self.maxPowerStepSeconds) / s.tauS)) * (powerW - avg)
                lastPowerAt = now
            }
        } else {
            averageW = powerW
            lastPowerAt = now
        }
        let avg = averageW ?? powerW
        let baseline = Self.percent(atWatts: avg, sortedPoints: s.points)

        var danger = false
        if let raw = highestC, raw.isFinite {
            if lastSampleAt != sampledAt {
                let dt = lastSampleAt.map { Swift.min(Swift.max(sampledAt - $0, 0), Self.maxIntegralStepSeconds) } ?? 0
                lastSampleAt = sampledAt
                updateTemperature(raw, at: sampledAt, settings: s)
                let error = (trimC ?? raw) - s.targetC
                let p = s.proportionalGain * error
                let lo = s.trimMinPercent, hi = s.trimMaxPercent
                // Conditional integration: not past the trim bounds, not into a saturated output,
                // not while another term decides.
                let pushesUp = error > 0, pushesDown = error < 0
                let unclamped = p + integral
                let blocked = (pushesUp && (!gate.up || unclamped >= hi)) || (pushesDown && (!gate.down || unclamped <= lo))
                if !blocked {
                    integral = Swift.min(Swift.max(integral + s.integralGain * error * dt, lo), hi)
                }
                lastTrim = Swift.min(Swift.max(p + integral, lo), hi)
            }
            if let smoothedC, s.dangerC > 0, smoothedC >= s.dangerC,
               let slope = slope(window: s.dangerWindowSeconds), slope > s.dangerMinSlopeCPerS {
                danger = true
            }
        } else if let seen = lastSampleAt, sampledAt - seen >= Self.staleAfterSeconds {
            // The chip temperature is gone: the baseline alone, no stale correction.
            let keep = (averageW, lastPowerAt)
            self = ThermalEngine()
            (averageW, lastPowerAt) = keep
        }

        var out = ThermalOutput()
        out.baselinePercent = baseline
        out.trimPercent = lastSampleAt == nil ? 0 : lastTrim
        out.averageW = avg
        out.tempC = trimC
        out.danger = danger
        let sum = Swift.min(Swift.max(baseline + out.trimPercent, 0), 100)
        out.candidate = sum
        out.percent = sum > 0 ? sum : nil
        return out
    }

    // MARK: Internals

    private mutating func updateTemperature(_ raw: Double, at t: TimeInterval, settings s: PowerFloorSettings) {
        let smoothed = smoothedC.map { $0 + s.emaAlpha * (raw - $0) } ?? raw
        smoothedC = smoothed
        if let held = trimC, smoothed < held, smoothed > held - s.fallHysteresisC {
            // A small fall: keep the level (jitter, or a dip that may come straight back).
        } else {
            trimC = smoothed
        }
        history.append(Sample(t: t, c: smoothed))
        history.removeAll { t - $0.t > s.dangerWindowSeconds }
    }

    /// Least-squares slope (C per second) of the smoothed samples in the window (the raw reading
    /// jitters by 1-2 C between reads, enough to fake a rise); nil until they span at least half of it.
    private func slope(window: Double) -> Double? {
        guard let first = history.first, let last = history.last, last.t - first.t >= window / 2 else { return nil }
        let n = Double(history.count)
        let mt = history.map(\.t).reduce(0, +) / n
        let mc = history.map(\.c).reduce(0, +) / n
        var num = 0.0, den = 0.0
        for s in history {
            num += (s.t - mt) * (s.c - mc)
            den += (s.t - mt) * (s.t - mt)
        }
        return den > 0 ? num / den : nil
    }

    /// Interpolated percent at `watts` on sorted points: 0 below the first point, flat above the last.
    static func percent(atWatts watts: Double, sortedPoints points: [PowerPoint]) -> Double {
        guard let first = points.first, let last = points.last, watts >= first.watts else { return 0 }
        if watts >= last.watts { return last.percent }
        for i in 1..<points.count where watts <= points[i].watts {
            let a = points[i - 1], b = points[i]
            let width = b.watts - a.watts
            guard width > 0 else { return b.percent }
            return a.percent + (b.percent - a.percent) * (watts - a.watts) / width
        }
        return last.percent
    }
}
