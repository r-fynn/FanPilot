import FanPilotKit
import XCTest
@testable import FanPilotSensors

/// The app-side hot set must judge temperatures exactly like the helper's failsafe: raw hotspots
/// shifted, held values ignored (see `HotSetRules`).
final class HotSetSemanticsTests: XCTestCase {
    private func reading(_ key: String, _ area: SensorArea, _ value: Double, held: Bool = false,
                         source: SensorSource = .smc) -> SensorReading {
        let sensor = Sensor(id: Sensor.makeID(source: source, key: key), key: key, name: key, area: area, source: source)
        return SensorReading(sensor: sensor, value: value, valid: Constants.isValidTemperature(value), held: held)
    }

    // MARK: Raw hotspots

    func testRawHotspotsCountTwentyDegreesLowerWhenAFilteredReadingExists() {
        let a = SensorAggregates.compute(from: [
            reading("Tp01", .cpu, 84.13627),          // filtered (float noise)
            reading("TVD0", .other, 87.70176),        // filtered rail
            reading("TCMz", .other, 106.828125),      // raw: exactly on the 1/64 C grid
        ])
        XCTAssertEqual(a.hotSetMax ?? 0, 87.70176, accuracy: 1e-6, "TCMz counts as 86.8: TVD0 leads")
        XCTAssertEqual(a.hotSetMaxSensorID, "smc:TVD0")

        let hot = SensorAggregates.compute(from: [reading("Tp01", .cpu, 84.13627), reading("TCMz", .other, 116.5)])
        XCTAssertEqual(hot.hotSetMax ?? 0, 96.5, accuracy: 1e-9, "a genuinely hot raw hotspot still counts, shifted")
    }

    func testWithoutAFilteredReferenceNothingIsShifted() {
        let a = SensorAggregates.compute(from: [reading("Tp01", .cpu, 84), reading("TCMz", .other, 106.828125)])
        XCTAssertEqual(a.hotSetMax, 106.828125)
        // Intel (sp78) never uses the rule.
        let intel = SensorAggregates.compute(from: [reading("TC0P", .cpu, 61.3), reading("TC1C", .cpu, 90.5)],
                                             shiftRawHotspots: false)
        XCTAssertEqual(intel.hotSetMax, 90.5)
    }

    func testOnlyTheHelpersKeyFamiliesAreShifted() {
        // HID die sensors and non-hot SMC keys are taken as they are, as the helper takes them.
        let a = SensorAggregates.compute(from: [
            reading("Tp01", .cpu, 70.3), reading("PMU tdie1", .soc, 90.5, source: .hid),
        ])
        XCTAssertEqual(a.hotSetMax, 90.5)
    }

    func testTheFilteredReferenceIsJudgedOnEveryRefresh() {
        let smc = InMemorySMC.appleSiliconFixture()
        Fixtures.setTemp(smc, "Tp01", 60)          // on the grid: no filtered reference yet
        Fixtures.setTemp(smc, "Tp05", 100.5)       // raw hotspot (uncatalogued -> Other)
        let engine = Fixtures.engine(smc: smc, hid: [], hardware: Fixtures.m2Pro)
        XCTAssertEqual(engine.refresh(uptime: 0).aggregates.hotSetMax ?? 0, 100.5, accuracy: 1e-6,
                       "every reading on the grid: plain values")
        Fixtures.setTemp(smc, "Tp01", 61.37)       // a filtered reading appears later
        XCTAssertEqual(engine.refresh(uptime: 2).aggregates.hotSetMax ?? 0, 80.5, accuracy: 1e-6,
                       "decided per refresh, not once at discovery")
    }

    // MARK: Regression: app hot set ~20 C above the helper's (M4 Pro, 2026-11-30)

    /// Recorded under a fine-tune on a `Mac16,8`: the helper's failsafe saw 81.8 C while the app's
    /// hot set (and `thermal-snapshot.json`) said 101.4 C. The app took `TVMR`, a filtered peak-hold
    /// rail outside the helper's key families, at face value.
    func testKeysOutsideTheHelpersFamiliesDoNotSpikeTheHotSet() {
        let a = SensorAggregates.compute(from: [
            reading("Tp0D", .cpu, 80.62045),          // filtered core (the "highest" sensor)
            reading("TVD0", .other, 79.92411),        // filtered rail
            reading("TVMR", .other, 101.40625),       // peak-hold rail: not in the helper's hot set
            reading("ftP7", .other, 79.92411),        // duplicate of TVD0, not a helper key
            reading("Ts0I", .other, 103.59375),       // raw skin key on the grid, not a helper key
            reading("TCMz", .other, 101.765625),      // raw hotspot: counts 81.77
            reading("Tp29", .other, 101.765625),      // raw hotspot
        ])
        XCTAssertEqual(a.hotSetMax ?? 0, 81.765625, accuracy: 1e-9, "what the helper's failsafe reports")
        XCTAssertEqual(a.hotSetMaxSensorID, "smc:TCMz")
    }

    /// The watch list that keeps hot "Other" sensors fresh between full passes ranks by the value
    /// that counts, so filtered rails are not crowded out by raw hotspots and carried over stale.
    func testWatchedOtherSensorsAreRankedByTheirHotSetValue() {
        let backing = Fixtures.m5ProSMC()
        Fixtures.setTemp(backing, "TCMz", 101.765625)  // raw: counts 81.77
        Fixtures.setTemp(backing, "Tp00", 100.5)       // raw: counts 80.5
        Fixtures.setTemp(backing, "Tp08", 99.25)       // raw: counts 79.25
        Fixtures.setTemp(backing, "TVD0", 85.3)        // filtered: leads the hot set
        Fixtures.setTemp(backing, "TVMR", 101.4)       // not a hot-set key at all
        let smc = CountingSMC(backing)
        let engine = Fixtures.engine(smc: smc, policy: PollingPolicy(otherInterval: 60, hidInterval: 60, watchedOtherCount: 3))
        let t0 = Date(timeIntervalSince1970: 4_000_000)
        let first = engine.refresh(now: t0)
        XCTAssertEqual(first.aggregates.hotSetMax ?? 0, 85.3, accuracy: 0.001)
        XCTAssertEqual(first.aggregates.hotSetMaxSensorID, "smc:TVD0")

        smc.resetCounts()
        Fixtures.setTemp(backing, "TVD0", 70.1)        // load drops
        let next = engine.refresh(now: t0.addingTimeInterval(2))
        XCTAssertEqual(smc.reads(of: "TVD0"), 1, "the leading filtered rail is watched")
        XCTAssertEqual(smc.reads(of: "TVMR"), 0, "a non-hot-set key is not watched")
        XCTAssertEqual(smc.reads(of: "Tp08"), 0)
        XCTAssertEqual(next.aggregates.hotSetMax ?? 0, 81.765625, accuracy: 0.001, "no stale 85.3 carried over")
        XCTAssertEqual(next.aggregates.hotSetMaxSensorID, "smc:TCMz")
    }

    // MARK: Held readings

    func testHeldReadingsAreMarkedAndLeftOutOfTheHotSet() {
        let smc = Fixtures.m5ProSMC()
        let engine = Fixtures.engine(smc: smc)
        Fixtures.setTemp(smc, "Tp04", 93.3)
        let live = engine.refresh(uptime: 0)
        XCTAssertEqual(live.reading(id: "smc:Tp04")?.held, false)
        XCTAssertEqual(live.aggregates.hotSetMax ?? 0, 93.3, accuracy: 0.01)

        Fixtures.setTemp(smc, "Tp04", 40)          // parked
        let parked = engine.refresh(uptime: 2)
        let held = parked.reading(id: "smc:Tp04")
        XCTAssertEqual(held?.held, true)
        XCTAssertEqual(held?.valid, true, "display keeps the last value")
        XCTAssertEqual(held?.value ?? 0, 93.3, accuracy: 0.01)
        XCTAssertLessThan(parked.aggregates.hotSetMax ?? 999, 90, "a held value does not drive the hot set")
        XCTAssertEqual(parked.aggregates.hotSetValidCount, live.aggregates.hotSetValidCount - 1)
        XCTAssertEqual(parked.aggregates.highestCPU ?? 0, 93.3, accuracy: 0.01, "display aggregates may keep it")
    }

    func testOnlyHeldHotSetCountsAsBlind() {
        let a = SensorAggregates.compute(from: [reading("Tp04", .cpu, 70.2, held: true), reading("TB0T", .battery, 30)])
        XCTAssertNil(a.hotSetMax)
        XCTAssertEqual(a.hotSetValidCount, 0)
    }

    func testTheHoldUsesTheMonotonicClockNotTheWallClock() {
        let smc = Fixtures.m5ProSMC()
        let engine = Fixtures.engine(smc: smc)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        _ = engine.refresh(now: t0, uptime: 100)
        smc.remove("TB1T")
        // The wall clock steps back an hour (NTP, the user): the hold must still end on time.
        let stepped = engine.refresh(now: t0.addingTimeInterval(-3600), uptime: 100 + SensorEngine.missingHoldSeconds + 1)
        XCTAssertEqual(stepped.reading(id: "smc:TB1T")?.valid, false)
        // And a step forward does not cut a hold short.
        let smc2 = Fixtures.m5ProSMC()
        let engine2 = Fixtures.engine(smc: smc2)
        _ = engine2.refresh(now: t0, uptime: 100)
        smc2.remove("TB1T")
        let jumped = engine2.refresh(now: t0.addingTimeInterval(86_400), uptime: 102)
        XCTAssertEqual(jumped.reading(id: "smc:TB1T")?.held, true)
    }

    func testReadingDecodesWithoutHeld() throws {
        let json = #"{"sensor":{"id":"smc:Tp04","key":"Tp04","name":"Core","area":"cpu","source":"smc"},"value":50.5,"valid":true}"#
        let decoded = try JSONDecoder().decode(SensorReading.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.held)
        let held = SensorReading(sensor: decoded.sensor, value: 50.5, valid: true, held: true)
        XCTAssertEqual(try JSONDecoder().decode(SensorReading.self, from: JSONEncoder().encode(held)), held)
        XCTAssertFalse(held.isLive)
    }

    // MARK: Parked-core placeholder

    func testOnlyCoreKeysTreatFortyAsAParkedPlaceholder() throws {
        let smc = InMemorySMC()
        Fixtures.setTemp(smc, "Tp04", 40)
        Fixtures.setTemp(smc, "Te05", 2.2)
        Fixtures.setTemp(smc, "TB0T", 40)       // battery: a real 40.0 C on its 0.1 C grid
        Fixtures.setTemp(smc, "TVD0", 40)
        let reader = SMCSensorReader(smc: smc)
        try reader.enumerate()
        XCTAssertTrue(reader.readValue("Tp04")?.isNaN ?? false)
        XCTAssertTrue(reader.readValue("Te05")?.isNaN ?? false)
        XCTAssertEqual(reader.readValue("TB0T"), 40)
        XCTAssertEqual(reader.readValue("TVD0"), 40)
    }
}
