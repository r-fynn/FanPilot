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

    func testSwitchingToBatteryReleasesAfterTheGraceAndTheReleaseDelay() {
        var h = harness(curvePolicy())
        for t in 0...20 { h.step(to: Double(t), temp: 30) }
        h.powerSource = .battery
        let grace = Int(FanController.adapterGraceSeconds)
        var released: Int?
        for t in 21...(20 + grace + 40) {
            let out = h.step(to: Double(t), temp: 30)
            if t < 20 + grace {
                XCTAssertEqual(out.driver(forFan: 0), .hold, "still held within the grace, t=\(t)")
                XCTAssertFalse(allAuto(out), "t=\(t)")
            } else if t > 20 + grace {
                XCTAssertEqual(out.driver(forFan: 0), .idle, "t=\(t)")
            }
            if released == nil, allAuto(out) { released = t }
        }
        let delay = Int(fastBoost.releaseDelaySeconds)
        XCTAssertNotNil(released)
        XCTAssertLessThanOrEqual(released ?? 999, 20 + grace + delay + 2)
        XCTAssertGreaterThan(released ?? 0, 20 + grace, "it eases first rather than dropping at once")
    }

    /// 2026-11-28 01:19-01:29: the charger connection dropped for a few seconds several times.
    func testBriefAdapterDropsNeverRelease() {
        var h = harness(curvePolicy())
        var t = 0
        func run(_ seconds: Int, on source: PowerSource) {
            h.powerSource = source
            for _ in 0..<seconds {
                t += 1
                let out = h.step(to: Double(t), temp: 30)
                XCTAssertFalse(out.directives.contains { $0.command == .auto }, "t=\(t) on \(source)")
                XCTAssertEqual(out.driver(forFan: 0), .hold, "t=\(t)")
            }
        }
        run(20, on: .adapter)
        for _ in 0..<5 {
            run(10, on: .battery)
            run(30, on: .adapter)
        }
        run(Int(FanController.adapterGraceSeconds) - 5, on: .battery)
    }

    func testTheGraceOnlyFollowsTheAdapterAndAResetEndsIt() {
        var h = harness(curvePolicy())
        for t in 0...10 { h.step(to: Double(t), temp: 30) }
        h.controller.reset()                 // wake, reconnect: the controller starts afresh
        h.powerSource = .battery
        for t in 11...40 {
            let out = h.step(to: Double(t), temp: 30)
            XCTAssertTrue(allAuto(out), "no adapter seen since the reset, t=\(t)")
            XCTAssertEqual(out.driver(forFan: 0), .idle)
        }
    }

    // MARK: Floor as the least speed on the adapter

    /// The owner's "a touch above minimum": with a term that asks for less, the floor still wins.
    func testFloorIsTheLeastSpeedOnTheAdapterEvenUnderASmallDemand() {
        var p = curvePolicy()
        p.hold.floorPercent = 5
        var h = harness(p)
        var out = h.step(to: 0, temp: 41)      // curve: 2.5 %
        for t in 1...30 { out = h.step(to: Double(t), temp: 41) }
        XCTAssertEqual(out.curvePercent ?? 0, 2.5, accuracy: 0.01)
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 5, limits: TestFans.leftLimits)))
        XCTAssertEqual(out.driver(forFan: 0), .hold)
        for t in 31...60 { out = h.step(to: Double(t), temp: 30) }   // nothing asks
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 5, limits: TestFans.leftLimits)))
        for t in 61...120 { out = h.step(to: Double(t), temp: 60) }  // curve 50 % > floor
        XCTAssertEqual(out.driver(forFan: 0), .curve(source: .highestCPU, tempC: 60))
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 50, limits: TestFans.leftLimits)))
    }

    func testFloorDoesNotApplyOnBattery() {
        var p = curvePolicy()
        p.hold.floorPercent = 5
        var h = harness(p)
        h.powerSource = .battery
        var out = h.step(to: 0, temp: 41)
        for t in 1...30 { out = h.step(to: Double(t), temp: 41) }
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 2.5, limits: TestFans.leftLimits)))
        XCTAssertEqual(out.driver(forFan: 0), .curve(source: .highestCPU, tempC: 41))
    }

    /// The thermal term at idle sits below a 5 % floor: the floor holds, and the trim's integral
    /// does not wind down meanwhile.
    func testFloorWithSmartCoolingAtIdle() {
        var p = curvePolicy(source: .highest)
        p.powerFloor = PowerFloorSettings()
        p.hold.floorPercent = 5
        var h = harness(p)
        h.powerW = 8.3        // baseline 23 %, trimmed by the full -20 % for a chip far below target
        var out = h.step(to: 0, temp: 40)
        for t in 1...300 { out = h.step(to: Double(t), temp: 40) }
        XCTAssertEqual(out.powerFloorPercent ?? 0, 3, accuracy: 0.05, "the thermal term asks for less than the floor")
        XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: 5, limits: TestFans.leftLimits)))
        XCTAssertEqual(out.driver(forFan: 0), .hold)
    }

    /// A released fan (macOS spinning it, mode 0) is taken by the hold at once: waiting out the
    /// engage delay gives macOS the time to idle-stop it, after which it cannot be taken.
    func testTheHoldTakesAReleasedFanWithoutTheEngageDelay() {
        var p = curvePolicy()
        p.boost.engageDelaySeconds = 20
        var h = harness(p)
        let out = h.step(to: 0, temp: 30)
        XCTAssertEqual(out.directives.map(\.command), [.rpm(1350), .rpm(1350)])
        XCTAssertEqual(out.driver(forFan: 0), .hold)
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

    /// The helper refused the followed fan because macOS stopped it at idle: the app releases the
    /// follower, and the gate then shows the wait instead of a command that never applied.
    func testAReleasedFollowerFallsBackToTheIdleStopGate() {
        var h = harness(curvePolicy())
        for t in 0..<10 { h.step(to: Double(t), temp: 30) }
        for i in h.fans.indices { h.fans[i].idleStopped = true }
        h.controller.releaseFollower(fan: 0)
        let out = h.step(to: 10, temp: 30)
        XCTAssertEqual(out.directive(forFan: 0)?.command, .auto)
        XCTAssertEqual(out.driver(forFan: 0), .idleStopped)
        XCTAssertEqual(out.directive(forFan: 1)?.command, .rpm(1350))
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
