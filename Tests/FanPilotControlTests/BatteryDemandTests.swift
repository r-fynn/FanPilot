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
}
