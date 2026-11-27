import XCTest
@testable import FanPilotSensors

final class SoCPowerTests: XCTestCase {
    func testUnitConversions() throws {
        let s = try XCTUnwrap(SoCPowerSample.from(channels: [
            (name: "CPU Energy", unit: "mJ", value: 3000),
            (name: "GPU", unit: "uJ", value: 20_000_000),
            (name: "ANE", unit: "nJ", value: 500_000_000),
            (name: "DRAM", unit: "mJ", value: 4000),
        ], intervalS: 2))
        XCTAssertEqual(s.cpuW, 1.5, accuracy: 1e-9)
        XCTAssertEqual(s.gpuW, 10, accuracy: 1e-9)
        XCTAssertEqual(s.aneW, 0.25, accuracy: 1e-9)
        XCTAssertEqual(s.dramW, 2, accuracy: 1e-9)
        XCTAssertEqual(s.socW, 13.75, accuracy: 1e-9)
        XCTAssertEqual(s.intervalS, 2, accuracy: 1e-12)
    }

    func testGPUEnergyAndDetailChannelsAreIgnored() throws {
        let s = try XCTUnwrap(SoCPowerSample.from(channels: [
            (name: "GPU", unit: "mJ", value: 1000),
            (name: "GPU Energy", unit: "nJ", value: 1_000_000_000),
            (name: "EACC_CPU0", unit: "mJ", value: 9999),
            (name: "PACC0_CPU1", unit: "mJ", value: 9999),
            (name: "DRAM", unit: "mJ", value: 0),
        ], intervalS: 1))
        XCTAssertEqual(s.gpuW, 1, accuracy: 1e-9)
        XCTAssertEqual(s.cpuW, 0, accuracy: 1e-12)
        XCTAssertEqual(s.socW, 1, accuracy: 1e-9)
    }

    func testUnknownUnitIsSkipped() throws {
        let s = try XCTUnwrap(SoCPowerSample.from(channels: [
            (name: "CPU Energy", unit: "J", value: 1000),
            (name: "DRAM", unit: "mJ", value: 1000),
        ], intervalS: 1))
        XCTAssertEqual(s.cpuW, 0, accuracy: 1e-12)
        XCTAssertEqual(s.dramW, 1, accuracy: 1e-9)
    }

    func testNonPositiveIntervalIsNil() {
        XCTAssertNil(SoCPowerSample.from(channels: [], intervalS: 0))
        XCTAssertNil(SoCPowerSample.from(channels: [], intervalS: -1))
    }

    func testLiveReader() throws {
        guard let reader = SoCPowerReader() else { throw XCTSkip("no IOReport Energy Model here") }
        XCTAssertNil(reader.sample())
        Thread.sleep(forTimeInterval: 0.5)
        let s = try XCTUnwrap(reader.sample())
        for v in [s.cpuW, s.gpuW, s.aneW, s.dramW, s.intervalS] { XCTAssertTrue(v.isFinite) }
        XCTAssertGreaterThanOrEqual(s.socW, 0)
        XCTAssertLessThanOrEqual(s.socW, 200)
    }
}
