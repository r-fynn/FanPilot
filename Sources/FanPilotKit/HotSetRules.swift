import Foundation

/// Shared emergency rules. The raw offset is an operational policy, not a calibration.
public enum HotSetRules {
    public struct Policy: Equatable, Sendable {
        public var name: String
        public var offsetC: Double
        public static func forModel(_ model: String) -> Policy {
            model == "Mac16,8" ? Policy(name: "Mac16,8-raw-minus20", offsetC: -rawHotspotOffsetC)
                : Policy(name: "unadjusted", offsetC: 0)
        }
    }
    public static let referenceHoldSeconds: TimeInterval = 10
    /// Keys that report a maximum over raw and filtered channels: on the grid only while a raw
    /// hotspot leads, off it while a filtered key leads. They are judged per reading, never
    /// remembered as filtered, or a raw lead would count unshifted for the rest of the run.
    public static let mixedMaxKeys: Set<String> = ["TCMz"]
    /// Preserve the decision briefly across reference loss; previously off-grid keys stay filtered
    /// (except `mixedMaxKeys`).
    public struct ShiftState: Sendable {
        private var lastReference: TimeInterval?
        public private(set) var filteredKeys: Set<String> = []
        public init() {}
        public mutating func update(samples: [(String, Double)], now: TimeInterval) -> Bool {
            for (key, value) in samples where usableTemperature(value) != nil && !isOnRawGrid(value) {
                if !mixedMaxKeys.contains(key) { filteredKeys.insert(key) }
                lastReference = now
            }
            return lastReference.map { now >= $0 && now - $0 <= referenceHoldSeconds } ?? false
        }
    }
    public static func isRawCandidate(_ key: String) -> Bool {
        key == "TCMz" || key.hasPrefix("Tp") || key.hasPrefix("Te")
    }
    public static func isParked(_ key: String, _ value: Double) -> Bool {
        (key.hasPrefix("Tp") || key.hasPrefix("Te")) && value == parkedPlaceholderC
    }
    public static func effectiveTemperature(_ value: Double, key: String, shiftRaw: Bool,
                                            filteredKeys: Set<String> = []) -> Double {
        effectiveTemperature(value, shiftRaw: shiftRaw && isRawCandidate(key) && !filteredKeys.contains(key))
    }

    /// Key-name prefixes of CPU, GPU and SoC sensors, across Apple Silicon generations and Intel.
    /// `Tm` is memory on M1/M2 and CPU on M5; including it is harmless either way.
    public static let smcKeyPrefixes = ["Tp", "Te", "Tm", "Tg", "TC", "TG", "TVD", "TPD", "TRD", "TUD"]
    /// Keys under a hot prefix that are not die temperatures (charger, power supply).
    public static let excludedSMCKeys: Set<String> = ["TCHP", "TPSP"]
    /// Anything at or above this is a garbage value, not a temperature.
    public static let garbageCeilingC: Double = 400
    /// Operational offset magnitude characterized only on Mac16,8 (docs/FORK.md).
    public static let rawHotspotOffsetC: Double = 20
    /// A parked core's `flt` key reads exactly this; it is a placeholder, not a raw reading.
    static let parkedPlaceholderC: Double = 40

    /// True for an SMC key name in the hot set.
    public static func isHotSMCKey(_ name: String) -> Bool {
        guard !excludedSMCKeys.contains(name) else { return false }
        return smcKeyPrefixes.contains { name.hasPrefix($0) }
    }

    /// A reading as a usable temperature, or nil for sentinels (zero, 4.0, -9200) and garbage.
    public static func usableTemperature(_ raw: Double) -> Double? {
        guard raw.isFinite, raw >= Constants.minValidTempC, raw < garbageCeilingC else { return nil }
        return raw
    }

    /// True for a value on the 1/64 C grid of a raw digital thermal sensor. Filtered keys carry float
    /// noise and land on the grid only by chance (about 1 in 2000).
    public static func isOnRawGrid(_ celsius: Double) -> Bool {
        guard celsius.isFinite else { return false }
        let steps = celsius * 64
        return steps == steps.rounded()
    }

    /// True for a usable value on the raw grid. A parked core's exact 40.0 is not one. Callers must
    /// only ask this of `flt` readings (Apple Silicon): Intel's `sp78` values sit on a 1/256 C grid
    /// and a quarter of them would look raw.
    public static func isRawHotspot(_ celsius: Double) -> Bool {
        usableTemperature(celsius) != nil && celsius != parkedPlaceholderC && isOnRawGrid(celsius)
    }

    /// True if any of `values` is a usable filtered (off-grid) temperature. Shifting raw readings
    /// needs such a reference: a Mac whose sensors all sit on the grid keeps the plain values.
    /// Stateless convenience for explicit-policy callers. Hardware providers use `ShiftState`
    /// with a monotonic reference hold and per-key filtered history.
    public static func hasFilteredReading<S: Sequence>(_ values: S) -> Bool where S.Element == Double {
        values.contains { usableTemperature($0) != nil && !isOnRawGrid($0) }
    }

    /// The value a hot-set reading counts as: shifted down by `rawHotspotOffsetC` when it is a raw
    /// hotspot and `shiftRaw` (a filtered reference exists) is true; else unchanged.
    public static func effectiveTemperature(_ celsius: Double, shiftRaw: Bool) -> Double {
        shiftRaw && isRawHotspot(celsius) ? celsius - rawHotspotOffsetC : celsius
    }
}
