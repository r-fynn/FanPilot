import FanPilotKit
import Foundation

/// The summary temperatures behind the menu bar slots, Auto Boost rules and the failsafe
/// (docs/SPEC.md 3.4). Values stay floating point.
///
/// Scope: the "Other" group is left out of the four user-facing aggregates. It is our own addition
/// (hundreds of rails and duplicates on a Mac like the M5 Pro) and including it would make
/// "Computer Average" mean something different from the curated sensor list the user sees. The
/// failsafe does not have that luxury: `hotSetMax` includes the hot "Other" sensors.
public struct SensorAggregates: Equatable, Sendable {
    /// Mean of valid sensors.
    public var computerAverage: Double?
    /// Maximum of valid sensors, and the sensor that holds it.
    public var highest: Double?
    public var highestSensorID: String?
    /// Mean and maximum over the CPU area. Fall back to SoC Die and then to the overall value when
    /// the CPU area has no valid reading.
    public var averageCPU: Double?
    public var highestCPU: Double?
    public var highestCPUSensorID: String?

    /// Fresh ordinary chip maximum for job pacing; raw hotspots and non-die Other rails excluded.
    public var pacingC: Double?
    public var pacingSensor: String?

    /// Hottest reading in the failsafe hot set, or nil if no hot-set sensor produced a usable
    /// number. Readings at or above the validity ceiling count here even though they are N/A for
    /// display: a runaway value must push the fans up, never be ignored (SPEC 2.4 #4).
    ///
    /// Same semantics as the helper's failsafe, so the app's emergency bypass and Target mode never
    /// react to something the helper would not: raw hotspot readings count
    /// `HotSetRules.rawHotspotOffsetC` lower while a filtered reading exists, and held (stale)
    /// readings do not count at all.
    public var hotSetMax: Double?
    public var hotSetMaxSensorID: String?
    /// Number of hot-set sensors with a live VALID reading (held values excluded). Zero means
    /// "blind": the helper must not keep fans in manual mode without being able to see temperatures
    /// (SPEC 4.5 #6).
    public var hotSetValidCount: Int

    public init(computerAverage: Double? = nil, highest: Double? = nil, highestSensorID: String? = nil,
                averageCPU: Double? = nil, highestCPU: Double? = nil, highestCPUSensorID: String? = nil,
                hotSetMax: Double? = nil, hotSetMaxSensorID: String? = nil, hotSetValidCount: Int = 0) {
        self.computerAverage = computerAverage
        self.highest = highest
        self.highestSensorID = highestSensorID
        self.averageCPU = averageCPU
        self.highestCPU = highestCPU
        self.highestCPUSensorID = highestCPUSensorID
        self.hotSetMax = hotSetMax
        self.hotSetMaxSensorID = hotSetMaxSensorID
        self.hotSetValidCount = hotSetValidCount
    }

    /// Computes all aggregates from one pass of readings.
    /// - Parameter shiftRawHotspots: explicit opt-in for characterized Mac16,8 `flt` keys.
    ///   Engines select the policy by hardware model; unknown models and Intel stay unadjusted.
    public static func compute(from readings: [SensorReading], shiftRawHotspots: Bool = false, shiftDecision: Bool? = nil, filteredKeys: Set<String> = [], sampledAt: TimeInterval? = nil) -> SensorAggregates {
        var result = SensorAggregates()

        let pacing = readings.filter { reading in
            guard !reading.held, HotSetRules.usableTemperature(reading.value) != nil,
                  sampledAt == nil || reading.sampledAt == sampledAt else { return false }
            let sensor = reading.sensor
            let key = sensor.key
            // Explicit filtered identities stay ordinary even on a grid collision.
            guard key != "TVMR", key != "TVMr" else { return false }
            let explicitRail = sensor.source == .smc && ["TVD0", "TCMb", "TCMz"].contains(key)
            guard [.cpu, .gpu, .soc].contains(sensor.area) || explicitRail else { return false }
            if sensor.source == .smc && HotSetRules.isParked(key, reading.value) { return false }
            if shiftRawHotspots && sensor.source == .smc && HotSetRules.isRawCandidate(key)
                && !filteredKeys.contains(key) && HotSetRules.isRawHotspot(reading.value) { return false }
            return true
        }
        if let top = pacing.max(by: { $0.value < $1.value }) {
            result.pacingC = top.value
            result.pacingSensor = top.sensor.id
        }

        let curated = readings.filter { $0.valid && $0.sensor.area != .other }
        if !curated.isEmpty {
            result.computerAverage = curated.map(\.value).reduce(0, +) / Double(curated.count)
            if let top = curated.max(by: { $0.value < $1.value }) {
                result.highest = top.value
                result.highestSensorID = top.sensor.id
            }
        }

        let cpu = curated.filter { $0.sensor.area == .cpu }
        let soc = curated.filter { $0.sensor.area == .soc }
        // CPU, else SoC die, else everything (SPEC 3.4).
        let cpuSource = !cpu.isEmpty ? cpu : (!soc.isEmpty ? soc : curated)
        if !cpuSource.isEmpty {
            result.averageCPU = cpuSource.map(\.value).reduce(0, +) / Double(cpuSource.count)
            if let top = cpuSource.max(by: { $0.value < $1.value }) {
                result.highestCPU = top.value
                result.highestCPUSensorID = top.sensor.id
            }
        }

        let hot = readings.filter { HotSet.contains($0.sensor) && !$0.held }
        for (reading, value) in zip(hot, hotSetValues(hot, shiftRawHotspots: shiftRawHotspots, reference: readings, shiftDecision: shiftDecision, filteredKeys: filteredKeys)) {
            let usable = HotSetRules.usableTemperature(reading.value) != nil
            guard usable else { continue }
            if reading.valid { result.hotSetValidCount += 1 }
            if result.hotSetMax == nil || value > result.hotSetMax! {
                result.hotSetMax = value
                result.hotSetMaxSensorID = reading.sensor.id
            }
        }
        return result
    }

    /// What each of `readings` counts as in the hot set: raw hotspots `HotSetRules.rawHotspotOffsetC`
    /// lower when `reference` (the whole sample) holds a live filtered hot-set reading.
    static func hotSetValues(_ readings: [SensorReading], shiftRawHotspots: Bool, reference: [SensorReading], shiftDecision: Bool? = nil, filteredKeys: Set<String> = []) -> [Double] {
        let shift = shiftRawHotspots && (shiftDecision ?? HotSetRules.hasFilteredReading(
            reference.filter { HotSet.contains($0.sensor) && !$0.held && $0.valid && followsRawRule($0) }.map { $0.value }))
        return readings.map {
            followsRawRule($0) ? HotSetRules.effectiveTemperature($0.value, key: $0.sensor.key, shiftRaw: shift, filteredKeys: filteredKeys) : $0.value
        }
    }

    /// The readings the helper's prefix scan judges by the raw-hotspot rule: SMC keys of its hot
    /// families. HID die sensors and the other "Other" rails are taken as they are, as the helper does.
    static func followsRawRule(_ reading: SensorReading) -> Bool {
        reading.sensor.source == .smc && HotSetRules.isHotSMCKey(reading.sensor.key)
    }

    /// The value a selector refers to, or nil when it has no valid input. `.sensor` needs the
    /// readings, so it is resolved by `SensorSnapshot.value(for:)`.
    public func value(for selector: SensorSelector) -> Double? {
        switch selector {
        case .computerAverage: return computerAverage
        case .highest: return highest
        case .averageCPU: return averageCPU
        case .highestCPU: return highestCPU
        case .sensor: return nil
        }
    }
}
