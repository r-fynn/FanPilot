import XCTest
import FanPilotKit
@testable import FanPilotControl

/// The hold floor on the adapter, the idle-stop gate and the power floor, through `FanController.update`.
final class HoldPolicyTests: XCTestCase {
    private let tp04 = "smc:Tp04"

    /// Curve with 0 % up to 40 C; the power floor is off unless a test turns it on.
    private func curvePolicy(source: SensorSelector = .highestCPU) -> Policy {
        var p = policy(mode: .curve)
        p.curve = CurveSettings(source: source, points: [CurvePoint(tempC: 40, percent: 0), CurvePoint(tempC: 80, percent: 100)],
                                emaAlpha: 1)
        p.battery.enabled = false
        p.powerFloor.enabled = false
        return p
    }

    private func harness(_ p: Policy) -> Harness {
        Harness(policy: p, fans: TestFans.inputs(actual: 1350), legacy: false)
    }

    private func allAuto(_ out: ControllerOutput) -> Bool { out.directives.allSatisfy { $0.command == .auto } }

    // MARK: Thermal term input

    /// The hot set includes rail sensors ("Other") that sit near 60 C at idle; the thermal trim must
    /// look at the chip (`highest`), not the hot set.
    func testTheTrimReadsTheChipNotTheRails() {
        var p = curvePolicy()
        p.powerFloor = PowerFloorSettings()
        var h = harness(p)
        h.powerW = 12
        var cool = TemperatureInputs.uniform(45, sampledAt: 0)
        cool.hotSetMax = 61
        let out = h.step(to: 0, temps: cool)
        // Baseline at 12 W: 40 + 30 * 2/7 = 48.6 %; the chip 30 C below target trims the full -20 %.
        XCTAssertEqual(out.powerFloorPercent ?? 0, 40 + 30.0 * 2 / 7 - 20, accuracy: 0.01)
        XCTAssertEqual(out.driver(forFan: 0), .thermal(watts: 12, tempC: 45))
    }

    // MARK: Hold

    func testAdapterHoldsAtMinimumAndNeverReleases() {
        var h = harness(curvePolicy())
        for t in 0...600 {
            let out = h.step(to: Double(t), temp: 30)
            XCTAssertEqual(out.directives.map(\.command), [.rpm(1350), .rpm(1350)], "t=\(t)")
            XCTAssertEqual(out.driver(forFan: 0), .hold, "t=\(t)")
        }
    }

    func testBatteryReleasesAndNamesIdle() {
        var h = harness(curvePolicy())
        h.powerSource = .battery
        for t in 0...30 {
            let out = h.step(to: Double(t), temp: 30)
            XCTAssertTrue(allAuto(out), "t=\(t)")
            XCTAssertEqual(out.driver(forFan: 0), .idle)
        }
    }

    func testSwitchingToBatteryReleasesAfterTheReleaseDelay() {
        var h = harness(curvePolicy())
        for t in 0...20 { h.step(to: Double(t), temp: 30) }
        h.powerSource = .battery
        var released: Int?
        for t in 21...60 {
            let out = h.step(to: Double(t), temp: 30)
            XCTAssertEqual(out.driver(forFan: 0), .idle)
            if released == nil, allAuto(out) { released = t }
        }
        let delay = Int(fastBoost.releaseDelaySeconds)
        XCTAssertNotNil(released)
        XCTAssertLessThanOrEqual(released ?? 99, 21 + delay + 2)
        XCTAssertGreaterThan(released ?? 0, 21, "it eases first rather than dropping at once")
    }

    func testHoldCanBeSwitchedOff() {
        var p = curvePolicy()
        p.hold.onAdapter = false
        var h = harness(p)
        for t in 0...60 {
            let out = h.step(to: Double(t), temp: 30)
            XCTAssertTrue(allAuto(out), "t=\(t)")
            XCTAssertEqual(out.driver(forFan: 0), .idle)
        }
    }

    func testFloorPercentSetsTheHeldSpeed() {
        var p = curvePolicy()
        p.hold.floorPercent = 30
        var h = harness(p)
        var out = h.step(to: 0, temp: 30)
        for t in 1...30 { out = h.step(to: Double(t), temp: 30) }
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 30, limits: TestFans.leftLimits)))
        XCTAssertEqual(out.directive(forFan: 1)?.command, .rpm(RPMMath.rpm(forPercent: 30, limits: TestFans.rightLimits)))
        XCTAssertEqual(out.driver(forFan: 0), .hold)
    }

    func testFloorIsCappedByMaxAutoPercent() {
        var p = curvePolicy()
        p.hold.floorPercent = 60
        p.maxAutoPercent = 40
        var h = harness(p)
        var out = h.step(to: 0, temp: 30)
        for t in 1...30 { out = h.step(to: Double(t), temp: 30) }
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 40, limits: TestFans.leftLimits)))
    }

    func testHoldIsIgnoredWhenTheCurvesSensorIsLost() {
        var h = harness(curvePolicy(source: .sensor(tp04)))
        func temps(_ t: Double, sensor: Double?) -> TemperatureInputs {
            var sensors = ["smc:Ta00": 50.0]
            if let sensor { sensors[tp04] = sensor }
            return TemperatureInputs(sampledAt: t, computerAverage: 50, highest: 50, averageCPU: 50, highestCPU: 50,
                                     hotSetMax: 50, sensors: sensors)
        }
        for t in 0...20 { h.step(to: Double(t), temps: temps(Double(t), sensor: 30)) }
        XCTAssertEqual(h.step(to: 21, temps: temps(21, sensor: 30)).driver(forFan: 0), .hold)
        var out = h.step(to: 22, temps: temps(22, sensor: nil))
        for t in 23...100 { out = h.step(to: Double(t), temps: temps(Double(t), sensor: nil)) }
        XCTAssertEqual(out.driver(forFan: 0), .lost)
        XCTAssertTrue(allAuto(out), "released, not held")
    }

    func testHoldIsIgnoredWhenAllSensorsAreLost() {
        var h = harness(curvePolicy())
        for t in 0...20 { h.step(to: Double(t), temp: 30) }
        var out = h.step(to: 21, temp: nil)
        for t in 22...60 { out = h.step(to: Double(t), temp: nil) }
        XCTAssertTrue(out.sensorsLost)
        XCTAssertEqual(out.driver(forFan: 0), .lost)
        XCTAssertTrue(allAuto(out))
    }

    // MARK: Idle-stop gate

    func testIdleStoppedFanGetsNoCommand() {
        var p = curvePolicy()
        p.powerFloor.enabled = true
        var h = harness(p)
        for i in h.fans.indices { h.fans[i].idleStopped = true }
        h.powerW = 33
        for t in 0..<20 {
            let out = h.step(to: Double(t), temp: 90)
            XCTAssertEqual(out.directives.map(\.command), [.auto, .auto], "t=\(t)")
            XCTAssertEqual(out.driver(forFan: 0), .idleStopped)
            XCTAssertNil(out.directive(forFan: 0)?.goalRPM)
            if t > 0 { XCTAssertTrue(out.commandsToSend.isEmpty, "t=\(t)") }
        }
    }

    func testFanIsTakenAtOnceWhenMacOSSpinsIt() {
        var p = curvePolicy()
        p.powerFloor.enabled = true
        p.boost.engageDelaySeconds = 20
        var h = harness(p)
        for i in h.fans.indices { h.fans[i].idleStopped = true }
        h.powerW = 33
        for t in 0..<10 { h.step(to: Double(t), temp: 30) }
        for i in h.fans.indices { h.fans[i].idleStopped = false }
        let out = h.step(to: 10, temp: 30)
        guard case .rpm? = out.directive(forFan: 0)?.command else { return XCTFail("\(out.directives)") }
        XCTAssertEqual(out.driver(forFan: 0), .thermal(watts: 33, tempC: 30))
    }

    func testIdleStopWithZeroEngageDelayAlsoTakesTheNextTick() {
        var p = curvePolicy()
        p.boost.engageDelaySeconds = 0
        var h = harness(p)
        for i in h.fans.indices { h.fans[i].idleStopped = true }
        for t in 0..<5 { XCTAssertEqual(h.step(to: Double(t), temp: 30).driver(forFan: 0), .idleStopped) }
        for i in h.fans.indices { h.fans[i].idleStopped = false }
        guard case .rpm? = h.step(to: 5, temp: 30).directive(forFan: 0)?.command else { return XCTFail() }
    }

    func testAFollowedFanKeepsItsCommandWhateverTheReadingSays() {
        var h = harness(curvePolicy())
        for t in 0..<10 { h.step(to: Double(t), temp: 30) }
        for i in h.fans.indices { h.fans[i].idleStopped = true }
        let out = h.step(to: 10, temp: 30)
        XCTAssertEqual(out.directives.map(\.command), [.rpm(1350), .rpm(1350)])
        XCTAssertEqual(out.driver(forFan: 0), .hold)
    }

    func testTheGateAlsoHoldsInAnEmergency() {
        var h = harness(curvePolicy())
        for i in h.fans.indices { h.fans[i].idleStopped = true }
        let out = h.step(to: 0, temp: 120)
        XCTAssertTrue(out.emergency)
        XCTAssertTrue(allAuto(out))
        XCTAssertEqual(out.driver(forFan: 0), .idleStopped)
    }

    // MARK: Power floor

    /// 33 W is past the last baseline point (21 W, 100 %); at the 75 C target the trim adds nothing.
    func testThermalTermAtHighPowerDemandsFullAndEngagesAtOnce() {
        var p = curvePolicy()
        p.powerFloor.enabled = true
        p.boost.engageDelaySeconds = 20
        var h = harness(p)
        h.powerW = 33
        let first = h.step(to: 0, temp: 75)
        guard case .rpm? = first.directive(forFan: 0)?.command else { return XCTFail("engage is immediate") }
        XCTAssertEqual(first.driver(forFan: 0), .thermal(watts: 33, tempC: 75))
        XCTAssertEqual(first.powerFloorPercent ?? 0, 100, accuracy: 0.001)
        var out = first
        for t in 1...12 { out = h.step(to: Double(t), temp: 75) }
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(TestFans.leftLimits.max.rounded()))
    }

    func testPowerFloorRespectsTheAutoCap() {
        var p = curvePolicy()
        p.powerFloor.enabled = true
        p.maxAutoPercent = 70
        var h = harness(p)
        h.powerW = 33
        XCTAssertEqual(h.step(to: 0, temp: 30).driver(forFan: 0), .ceiling(percent: 70))
    }

    func testWithoutPowerTheFloorChangesNothing() {
        var on = curvePolicy()
        on.powerFloor.enabled = true
        let off = curvePolicy()
        var a = harness(on), b = harness(off)
        for t in 0..<120 {
            let temp = 30 + 60 * abs(sin(Double(t) / 20))
            let x = a.step(to: Double(t), temp: temp), y = b.step(to: Double(t), temp: temp)
            XCTAssertEqual(x.directives, y.directives, "t=\(t)")
            XCTAssertEqual(x.drivers, y.drivers, "t=\(t)")
            XCTAssertNil(x.powerFloorPercent)
        }
    }

    func testALostModeInputIgnoresThePowerFloor() {
        var p = curvePolicy(source: .sensor(tp04))
        p.powerFloor.enabled = true
        var h = harness(p)
        h.powerW = 33
        let temps = TemperatureInputs(sampledAt: 0, computerAverage: 50, highest: 50, averageCPU: 50, highestCPU: 50,
                                      hotSetMax: 50, sensors: ["smc:Ta00": 50])
        let out = h.step(to: 0, temps: temps)
        XCTAssertEqual(out.driver(forFan: 0), .lost)
        XCTAssertTrue(allAuto(out))
        XCTAssertNotNil(out.powerFloorPercent, "it is reported, just not allowed to decide")
    }
}
