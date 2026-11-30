import FanPilotKit
import XCTest
@testable import FanPilotSensors

final class PacingTests: XCTestCase {
    private func reading(_ key: String, _ area: SensorArea, _ value: Double,
                         at: Double = 100, held: Bool = false) -> SensorReading {
        let sensor = Sensor(id: "smc:" + key, key: key, name: key, area: area, source: .smc)
        return SensorReading(sensor: sensor, value: value, valid: Constants.isValidTemperature(value),
                             held: held, sampledAt: at)
    }

    func testPacingExcludesRawParkedNonDieAndStaleReadings() {
        let a = SensorAggregates.compute(from: [
            reading("TVD0", .other, 92), // grid collision remains ordinary
            reading("TCMb", .other, 91.3), reading("TCMz", .other, 117),
            reading("Tp29", .cpu, 118), reading("Te05", .cpu, 40),
            reading("TVMR", .soc, 120), reading("TVMr", .soc, 119),
            reading("TUD0", .other, 115), reading("ftG2", .gpu, 110, at: 99),
            reading("Tp01", .cpu, 108.3, held: true), reading("TB0T", .battery, 99),
        ], shiftRawHotspots: true, sampledAt: 100)
        XCTAssertEqual(a.pacingC, 92)
        XCTAssertEqual(a.pacingSensor, "smc:TVD0")
    }

    func testMixedTCMzAndPreviouslyFilteredCoreUseOrdinaryScale() {
        let a = SensorAggregates.compute(from: [reading("TCMz", .other, 96.3), reading("Tp01", .cpu, 100)],
                                         shiftRawHotspots: true, filteredKeys: ["Tp01"], sampledAt: 100)
        XCTAssertEqual(a.pacingC, 100)
        XCTAssertEqual(a.pacingSensor, "smc:Tp01")
        let mixed = SensorAggregates.compute(from: [reading("TCMz", .other, 96.3)],
                                             shiftRawHotspots: true, sampledAt: 100)
        XCTAssertEqual(mixed.pacingC, 96.3)
    }

    func testPacingIsUnknownWithoutFreshOrdinaryCoverage() {
        let a = SensorAggregates.compute(from: [reading("TCMz", .other, 117), reading("TVD0", .other, 90, at: 99)],
                                         shiftRawHotspots: true, sampledAt: 100)
        XCTAssertNil(a.pacingC)
        XCTAssertNil(a.pacingSensor)
    }

    func testSnapshotPublishesFreshPacingAndPinsRailsEveryRefresh() throws {
        let smc = Fixtures.m5ProSMC()
        Fixtures.setTemp(smc, "TVD0", 92)
        Fixtures.setTemp(smc, "TCMb", 93.3)
        Fixtures.setTemp(smc, "TCMz", 117)
        let engine = Fixtures.engine(smc: smc, hid: [], hardware: HardwareInfo(model: "Mac16,8", isAppleSilicon: true),
                                     policy: PollingPolicy(otherInterval: 60, hidInterval: 60, watchedOtherCount: 0))
        let t = Date(timeIntervalSince1970: 100)
        _ = engine.refresh(now: t)
        Fixtures.setTemp(smc, "TCMb", 94.3)
        let snapshot = engine.refresh(now: t.addingTimeInterval(2))
        XCTAssertEqual(snapshot.aggregates.pacingC ?? 0, 94.3, accuracy: 0.001)
        XCTAssertEqual(snapshot.aggregates.pacingSensor, "smc:TCMb")
        XCTAssertEqual(snapshot.reading(id: "smc:TVD0")?.sampledAt, 102)
        XCTAssertEqual(snapshot.reading(id: "smc:TCMb")?.sampledAt, 102)
        let base = ThermalSnapshot(t: 102, highest: nil, hotset: nil, battery: nil, socW: nil, failsafe: false, fans: [])
        let published = snapshot.thermalMeasurements(into: base)
        XCTAssertEqual(published.pacingC, snapshot.aggregates.pacingC)
        XCTAssertEqual(published.pacingSensor, "smc:TCMb")
    }
}
