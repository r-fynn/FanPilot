import FanPilotKit
import FanPilotSensors
import Foundation

/// Hot-set provider backed by the shared sensor stack (`SensorEngine`): the catalog and
/// classification the app shows, restricted to the areas that matter for the failsafe: CPU cores,
/// GPU regions and SoC die temperatures (docs/SPEC.md 3.4).
///
/// The sensor stack's own `hotSetMax` aggregate is deliberately not used. It also includes
/// prefix-matched keys from the "Other" group, and on the M5 Pro those include limit-like constants
/// (`TVMX`, `TVms`, `ftRf` all read exactly 61.0), which would trip the failsafe on a Mac whose
/// constant happens to be 95 or more. The remaining rails (`TVD*`, `TCMb`, `TPD*`, ...) are covered
/// by `SMCHotSetReader`, whose key list is explicit.
public final class SensorsHotSetProvider: HotSetProvider {
    public static let failsafeAreas: Set<SensorArea> = [.cpu, .gpu, .soc]

    private let policy: HotSetRules.Policy
    private var shiftState = HotSetRules.ShiftState()
    private let smc: SMCClient
    private var floatKeys: Set<String> = []
    private let engine: SensorEngine
    private var prepared = false

    /// - Parameter hidProvider: replaces the live HID read (tests); nil reads the real sensors.
    public init(smc: SMCClient, hardware: HardwareInfo = .current(), hidProvider: SensorEngine.HIDProvider? = nil) {
        self.smc = smc
        self.policy = .forModel(hardware.model)
        if let hidProvider {
            self.engine = SensorEngine(smc: smc, hardware: hardware, hidProvider: hidProvider)
        } else {
            self.engine = SensorEngine(smc: smc, hardware: hardware)
        }
    }

    public func refresh() {
        do {
            if prepared {
                try engine.reenumerate()
            } else {
                try engine.prepare()
                prepared = true
            }
            floatKeys = Set(engine.sensors.filter { sensor in
                guard sensor.source == .smc, let key = FourCC(sensor.key) else { return false }
                return (try? smc.keyInfo(key).type) == .flt
            }.map(\.key))
            HelperLog.info("sensor stack: \(engine.sensors.count) sensors (catalog \(engine.currentPlan.catalogModel ?? "heuristic"))")
        } catch {
            HelperLog.error("sensor discovery failed: \(error)")
        }
    }

    public func read() -> HotSetReading {
        var best: Double?
        var bestID: String?
        var count = 0
        // A held reading is the sensor's last value repeated while it has none (a parked core): to
        // the failsafe it is missing. Counting it would let a stale cool value mask a hot machine
        // and keep a blind helper believing it can see.
        let snapshot = engine.refresh()
        let readings = snapshot.readings.filter { Self.failsafeAreas.contains($0.sensor.area) && !$0.held }
        // Same model policy as the prefix reader/app, with an independent monotonic reference hold.
        let ruled = { (reading: SensorReading) in
            self.engine.hardware.isAppleSilicon && reading.sensor.source == .smc
                && HotSetRules.isHotSMCKey(reading.sensor.key)
        }
        let reference = shiftState.update(samples: readings.filter { ruled($0) }.map { ($0.sensor.key, $0.value) },
                                          now: ProcessInfo.processInfo.systemUptime)
        let shift = policy.offsetC != 0 && reference
        for reading in readings {
            // A reading above the display range is N/A for the UI but is exactly what the failsafe
            // must not ignore. Non-finite values and sentinels are not usable.
            guard HotSetRules.usableTemperature(reading.value) != nil else { continue }
            count += 1
            let value = ruled(reading) ? HotSetRules.effectiveTemperature(reading.value, key: reading.sensor.key, shiftRaw: shift, filteredKeys: shiftState.filteredKeys) : reading.value
            if best == nil || value > best! {
                best = value
                bestID = reading.sensor.id + (value != reading.value
                    ? " (raw \(reading.value) C + policy offset \(policy.offsetC) C; \(policy.name))" : "")
            }
        }
        var result = HotSetReading(maxTempC: best, hottest: bestID, sensorCount: count)
        let fresh = snapshot.readings.filter {
            !$0.held && $0.sampledAt == snapshot.timestamp.timeIntervalSince1970
                && (Self.failsafeAreas.contains($0.sensor.area)
                    || ($0.sensor.source == .smc && HotSetRules.isHotSMCKey($0.sensor.key)))
        }
        let acquiredAt = ProcessInfo.processInfo.systemUptime
        result.shadowSamples = fresh.map {
            ShadowSample(key: $0.sensor.source == .smc ? $0.sensor.key : "hid:" + $0.sensor.key,
                         value: $0.value, isFloat: floatKeys.contains($0.sensor.key), sampledAt: acquiredAt, conservativeRaw: !shift)
        }
        return result
    }
}
