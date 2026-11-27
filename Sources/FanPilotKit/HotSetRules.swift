import Foundation

/// Hot-set rules shared by the root helper's failsafe and the app's emergency / Target logic, so the
/// two can never disagree about which temperature counts (docs/SPEC.md 3.4, 4.5 #6).
///
/// Raw hotspots: on the M4 Pro (`Mac16,8`) 43 keys (`TCMz`, `Tpx*`, `Tex*`, uncatalogued `Tp??`/`Te??`)
/// report unfiltered digital thermal sensors on an exact 1/64 C grid. They read 16-22 C above the
/// filtered keys at light load but only 6-14 C above them under heavy combined CPU+GPU load (where
/// the filtered `TCMb`/`TVD0` genuinely reach 100-108 C with the fans at maximum). Taken at face
/// value they would hold the failsafe on at every heavy workload; shifted down by
/// `rawHotspotOffsetC` they still trip it, at trigger + 20 C, and the filtered keys carry the rest.
///
/// Judged per reading, not per key: `TCMz` is a maximum over raw and filtered keys and takes
/// whichever wins, so it is on the grid only while a raw hotspot leads.
public enum HotSetRules {
    /// Key-name prefixes of CPU, GPU and SoC sensors, across Apple Silicon generations and Intel.
    /// `Tm` is memory on M1/M2 and CPU on M5; including it is harmless either way.
    public static let smcKeyPrefixes = ["Tp", "Te", "Tm", "Tg", "TC", "TG", "TVD", "TPD", "TRD", "TUD"]
    /// Keys under a hot prefix that are not die temperatures (charger, power supply).
    public static let excludedSMCKeys: Set<String> = ["TCHP", "TPSP"]
    /// Anything at or above this is a garbage value, not a temperature.
    public static let garbageCeilingC: Double = 400
    /// How much lower a raw hotspot reading counts. See the type comment.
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
    /// Evaluated per sample rather than once at discovery, so a reference that appears or vanishes
    /// later (a parked cluster at discovery time, a key that only reports under load) is picked up.
    public static func hasFilteredReading<S: Sequence>(_ values: S) -> Bool where S.Element == Double {
        values.contains { usableTemperature($0) != nil && !isOnRawGrid($0) }
    }

    /// The value a hot-set reading counts as: shifted down by `rawHotspotOffsetC` when it is a raw
    /// hotspot and `shiftRaw` (a filtered reference exists) is true; else unchanged.
    public static func effectiveTemperature(_ celsius: Double, shiftRaw: Bool) -> Double {
        shiftRaw && isRawHotspot(celsius) ? celsius - rawHotspotOffsetC : celsius
    }
}
