import XCTest
import FanPilotKit
@testable import FanPilotControl

final class BatteryDemandTests: XCTestCase {
    private let s = BatterySettings(enabled: true, startC: 35, fullC: 45, maxPercent: 60)

    func testBelowAndAtStartDemandNothing() {
        XCTAssertNil(BatteryDemand.percent(batteryC: 20, settings: s))
        XCTAssertNil(BatteryDemand.percent(batteryC: 35, settings: s))
    }

    func testLinearBetweenStartAndFull() {
        XCTAssertEqual(BatteryDemand.percent(batteryC: 40, settings: s)!, 30, accuracy: 1e-9)
        XCTAssertEqual(BatteryDemand.percent(batteryC: 45, settings: s)!, 60, accuracy: 1e-9)
    }

    func testCappedAboveFull() {
        XCTAssertEqual(BatteryDemand.percent(batteryC: 70, settings: s)!, 60, accuracy: 1e-9)
    }

    func testDisabledOrMissingTemperatureDemandsNothing() {
        var off = s
        off.enabled = false
        XCTAssertNil(BatteryDemand.percent(batteryC: 50, settings: off))
        XCTAssertNil(BatteryDemand.percent(batteryC: nil, settings: s))
        XCTAssertNil(BatteryDemand.percent(batteryC: .nan, settings: s))
        XCTAssertNil(BatteryDemand.percent(batteryC: 50, settings: BatterySettings(maxPercent: 0)))
    }

    func testDefaultsAskForFullSpeedByThirtyThree() {
        let d = BatterySettings()
        XCTAssertNil(BatteryDemand.percent(batteryC: 30, settings: d))
        XCTAssertEqual(BatteryDemand.percent(batteryC: 31.5, settings: d)!, 50, accuracy: 1e-9)
        XCTAssertEqual(BatteryDemand.percent(batteryC: 33, settings: d)!, 100, accuracy: 1e-9)
    }

    func testOnlyARisingTrendLooksAhead() {
        let d = BatterySettings()                                   // 120 s lookahead
        // 31 C rising 0.5 C/min: judged as 32 C.
        XCTAssertEqual(BatteryDemand.percent(batteryC: 31, slopeCPerS: 0.5 / 60, settings: d)!, 200.0 / 3, accuracy: 1e-6)
        XCTAssertEqual(BatteryDemand.percent(batteryC: 31, slopeCPerS: -0.01, settings: d)!, 100.0 / 3, accuracy: 1e-6,
                       "a cooling pack is judged by its reading")
        XCTAssertNotNil(BatteryDemand.percent(batteryC: 29.5, slopeCPerS: 0.01, settings: d), "acts before 30 C")
    }

    func testTrendEstimatesASteadyRise() {
        var trend = BatteryTrend()
        let s = BatterySettings()
        var slope: Double?
        for t in 0...1800 { slope = trend.update(batteryC: 28 + 0.002 * Double(t), sampledAt: Double(t), settings: s) }
        XCTAssertEqual(slope ?? 0, 0.002, accuracy: 0.0001)
        // A repeated sample (same timestamp) changes nothing; flat readings bring it back to 0.
        XCTAssertEqual(trend.update(batteryC: 99, sampledAt: 1800, settings: s), slope)
        for t in 1801...4000 { slope = trend.update(batteryC: 31.6, sampledAt: Double(t), settings: s) }
        XCTAssertEqual(slope ?? 1, 0, accuracy: 0.0001)
    }
}
