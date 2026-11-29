import Foundation
import FanPilotKit

/// One recorded moment: what the controller would have seen.
public struct ReplaySample: Equatable, Sendable {
    public var t: TimeInterval
    public var hotSetC: Double?
    /// The chip's hottest reading as the live `TemperatureInputs.highest` sees it (filtered sensors,
    /// not the hot set). nil means unknown: it is never replaced by the hot set.
    public var highestC: Double?
    public var highestCPUC: Double?
    public var batteryC: Double?
    public var socW: Double?
    /// Recorded mean RPM, used as the takeover start speed.
    public var fanRPM: Double?
    public var idleStopped: Bool

    public init(t: TimeInterval, hotSetC: Double? = nil, highestC: Double? = nil, highestCPUC: Double? = nil,
                batteryC: Double? = nil, socW: Double? = nil, fanRPM: Double? = nil, idleStopped: Bool = false) {
        self.t = t
        self.hotSetC = hotSetC
        self.highestC = highestC
        self.highestCPUC = highestCPUC
        self.batteryC = batteryC
        self.socW = socW
        self.fanRPM = fanRPM
        self.idleStopped = idleStopped
    }
}

public struct ReplayStep: Equatable, Sendable {
    public var t: TimeInterval
    /// nil = released to the system.
    public var percent: Double?
    public var driver: DemandDriver?
}

public struct ReplaySummary: Equatable, Sendable {
    public var durationS: Double
    public var secondsReleased: Double
    /// Released while the hot set was at least 70 C.
    public var secondsReleasedWarm: Double
    /// Percent >= 99.
    public var secondsAtFull: Double
    /// Percent >= 90.
    public var secondsAtOrAbove90: Double
    /// Transitions held -> released.
    public var releases: Int
    /// First sample with `socW >= 20` to the first step with percent >= 99.
    public var secondsToFullAfterLoad: Double?
    /// Released counts as 0.
    public var meanPercent: Double
}

public enum ReplayError: Error, Equatable, CustomStringConvertible {
    case missingColumn(String)

    public var description: String {
        switch self {
        case .missingColumn(let name): return "samples CSV has no '\(name)' column"
        }
    }
}

public enum Replay {
    public static let warmC = 70.0
    public static let loadW = 20.0

    /// The policy actually replayed: when no fan takes control, every fan goes to Curve. The flag says so.
    public static func effectivePolicy(_ policy: Policy, fanCount: Int) -> (policy: Policy, forcedCurve: Bool) {
        if (0..<fanCount).contains(where: { policy.fanPolicy(at: $0).mode != .auto }) { return (policy, false) }
        var p = policy
        p.setMode(.curve, fanCount: fanCount)
        return (p, true)
    }

    /// The app treats a sensor frame older than this as no data (`AppModel` uses
    /// `max(15, 3 x interval + 5)` s); replay does the same.
    public static let staleAfterSeconds: TimeInterval = 15

    /// Runs a fresh FanController over the samples at a fixed tick, holding each sample until the next.
    /// As live: a held sample keeps its own timestamp (the engines see no new reading until the next
    /// one) and becomes no data once older than `staleAfterSeconds`; a fan recorded as idle-stopped
    /// by macOS is reported so (`honourIdleStop`, on by default).
    public static func run(samples: [ReplaySample], policy: Policy, powerSource: PowerSource = .adapter,
                           limits: FanLimits = FanLimits(min: 2317, max: 7826), fanCount: Int = 2,
                           tickSeconds: TimeInterval = 1, honourIdleStop: Bool = true)
        -> (steps: [ReplayStep], summary: ReplaySummary) {
        var summary = ReplaySummary(durationS: 0, secondsReleased: 0, secondsReleasedWarm: 0, secondsAtFull: 0,
                                    secondsAtOrAbove90: 0, releases: 0, secondsToFullAfterLoad: nil, meanPercent: 0)
        guard let first = samples.first, let last = samples.last, tickSeconds > 0 else { return ([], summary) }
        let policy = effectivePolicy(policy, fanCount: fanCount).policy
        let start = first.t
        let duration = Swift.max(0, last.t - start)
        summary.durationS = duration
        var controller = FanController()
        var steps: [ReplayStep] = []
        var loadStart: TimeInterval?
        var sumPercent = 0.0
        var wasHeld = false
        var cursor = 0
        var t = 0.0
        repeat {
            while cursor + 1 < samples.count, samples[cursor + 1].t - start <= t { cursor += 1 }
            let s = samples[cursor]
            if loadStart == nil, let w = s.socW, w >= loadW { loadStart = Swift.max(t, s.t - start) }
            let sampledAt = s.t - start
            let temps = t - sampledAt > staleAfterSeconds ? TemperatureInputs.none
                : TemperatureInputs(sampledAt: sampledAt, highest: s.highestC,
                                    highestCPU: s.highestCPUC, hotSetMax: s.hotSetC, battery: s.batteryC)
            let inputs = (0..<fanCount).map {
                FanInput(index: $0, limits: limits, actualRPM: s.fanRPM, canControl: true,
                         idleStopped: honourIdleStop && s.idleStopped)
            }
            let out = controller.update(policy: policy, fans: inputs, temps: temps, powerSource: powerSource,
                                        powerW: s.socW, now: t)
            var percent: Double?
            if case .rpm(let rpm)? = out.directive(forFan: 0)?.command {
                percent = RPMMath.percent(forRPM: rpm, limits: limits)
            }
            steps.append(ReplayStep(t: t, percent: percent, driver: out.driver(forFan: 0)))

            sumPercent += (percent ?? 0) * tickSeconds
            if percent == nil {
                summary.secondsReleased += tickSeconds
                if (s.hotSetC ?? 0) >= warmC { summary.secondsReleasedWarm += tickSeconds }
                if wasHeld { summary.releases += 1 }
            }
            if let p = percent, p >= 90 { summary.secondsAtOrAbove90 += tickSeconds }
            if let p = percent, p >= 99 {
                summary.secondsAtFull += tickSeconds
                if summary.secondsToFullAfterLoad == nil, let l = loadStart { summary.secondsToFullAfterLoad = t - l }
            }
            wasHeld = percent != nil
            t += tickSeconds
        } while t < duration
        summary.meanPercent = sumPercent / (Double(steps.count) * tickSeconds)
        return (steps, summary)
    }

    /// bench.py samples CSV: needs columns t, hotset, soc; uses highest, highestCPU, gpu_max, battery_max,
    /// fan_rpm_mean, fan_modes ("3;3" -> idleStopped) when present. Without a `highest` column the
    /// chip's highest is the larger of highestCPU and gpu_max (bench.py's filtered maximum), never
    /// the hot set. Empty cells -> nil. Throws on a missing required column.
    public static func parseBenchCSV(_ text: String) throws -> [ReplaySample] {
        let lines = text.split(whereSeparator: \.isNewline).map { String($0) }
        guard let header = lines.first else { throw ReplayError.missingColumn("t") }
        let names = header.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        func column(_ name: String) -> Int? { names.firstIndex(of: name) }
        func required(_ name: String) throws -> Int {
            guard let i = column(name) else { throw ReplayError.missingColumn(name) }
            return i
        }
        let tCol = try required("t"), hotCol = try required("hotset"), socCol = try required("soc")
        let cpuCol = column("highestCPU"), batCol = column("battery_max"), rpmCol = column("fan_rpm_mean"),
            modeCol = column("fan_modes"), highestCol = column("highest"), gpuCol = column("gpu_max")

        var samples: [ReplaySample] = []
        for line in lines.dropFirst() {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            func number(_ col: Int?) -> Double? {
                guard let col, col < cells.count, let v = Double(cells[col]), v.isFinite else { return nil }
                return v
            }
            guard let t = number(tCol) else { continue }
            var stopped = false
            if let modeCol, modeCol < cells.count {
                let modes = cells[modeCol].split(separator: ";").map { Int($0.trimmingCharacters(in: .whitespaces)) }
                stopped = !modes.isEmpty && modes.allSatisfy { $0 == FanStatus.idleStopMode }
            }
            let highest = number(highestCol) ?? [number(cpuCol), number(gpuCol)].compactMap { $0 }.max()
            samples.append(ReplaySample(t: t, hotSetC: number(hotCol), highestC: highest, highestCPUC: number(cpuCol),
                                        batteryC: number(batCol), socW: number(socCol), fanRPM: number(rpmCol),
                                        idleStopped: stopped))
        }
        return samples
    }
}
