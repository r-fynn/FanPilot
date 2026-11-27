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
