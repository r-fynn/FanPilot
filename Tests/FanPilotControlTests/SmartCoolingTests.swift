import XCTest
import FanPilotKit
@testable import FanPilotControl

/// The redesigned Smart Cooling through `FanController.update`, with the shipped defaults.
final class SmartCoolingTests: XCTestCase {
    private func smart() -> Harness {
        var p = Policy()
        p.setMode(.curve, fanCount: 2)
        return Harness(policy: p, fans: TestFans.inputs(actual: 1350), legacy: false)
    }

    private func temps(_ c: Double, at t: Double, battery: Double? = nil) -> TemperatureInputs {
        var x = TemperatureInputs.uniform(c, sampledAt: t)
        x.battery = battery
        return x
    }

    func testACoolChipOnTheAdapterHoldsTheMinimum() {
        var h = smart()
        h.powerW = 5
        var out: ControllerOutput?
        for t in 0...60 { out = h.step(to: Double(t), temps: temps(45, at: Double(t), battery: 28)) }
        XCTAssertEqual(out?.driver(forFan: 0), .hold)
        XCTAssertEqual(out?.directives.map(\.command), [.rpm(1350), .rpm(1350)])
        XCTAssertNil(out?.powerFloorPercent)
        XCTAssertEqual(out?.curvePercent, 0, "the backstop is 0 below 50 C")
    }

    /// Moderate sustained power with a cool chip: the baseline less the full -20 % trim, not 100 %.
    func testModeratePowerWithACoolChipAsksForAModestSpeed() {
        var h = smart()
        h.powerW = 12
        var out: ControllerOutput?
        for t in 0...120 { out = h.step(to: Double(t), temps: temps(55, at: Double(t))) }
        XCTAssertEqual(out?.powerFloorPercent ?? 0, 40 + 30.0 * 2 / 7 - 20, accuracy: 0.01)
        XCTAssertEqual(out?.driver(forFan: 0), .thermal(watts: 12, tempC: 55))
    }

    func testDangerSnapsToFullAtOnce() {
        var h = smart()
        h.powerW = 13.5
        var out = h.step(to: 0, temps: temps(70, at: 0))
        var snapped: Int?
        for t in 1...30 {
            out = h.step(to: Double(t), temps: temps(70 + Double(t), at: Double(t)))   // 1 C/s rise
            if snapped == nil, case .danger? = out.driver(forFan: 0) { snapped = t }
        }
        guard let snapped else { return XCTFail("no danger") }
        var h2 = smart()
        h2.powerW = 13.5
        _ = h2.step(to: 0, temps: temps(70, at: 0))
        var at: ControllerOutput?
        for t in 1...snapped { at = h2.step(to: Double(t), temps: temps(70 + Double(t), at: Double(t))) }
        XCTAssertEqual(at?.directive(forFan: 0)?.command, .rpm(TestFans.leftLimits.max), "no ramp: full speed this tick")
        XCTAssertLessThan(snapped, 15, "fires soon after the smoothed chip crosses 78 C")
    }

    /// The glide down: the whole range in about 45 s (the default), with no hold first.
    func testRampDownTakesAboutFortyFiveSecondsAcrossTheRange() {
        var h = smart()
        h.policy.curve = CurveSettings(source: .highest, points: [CurvePoint(tempC: 40, percent: 0), CurvePoint(tempC: 60, percent: 100)],
                                       emaAlpha: 1)
        h.policy.powerFloor.enabled = false
        for t in 0...10 { h.step(to: Double(t), temps: temps(70, at: Double(t))) }
        XCTAssertEqual(h.step(to: 11, temps: temps(70, at: 11)).directive(forFan: 0)?.command, .rpm(TestFans.leftLimits.max))
        var reached: Int?
        for t in 12...120 {
            let out = h.step(to: Double(t), temps: temps(30, at: Double(t)))
            if reached == nil, out.directive(forFan: 0)?.command == .rpm(TestFans.leftLimits.min) { reached = t - 12 }
        }
        XCTAssertEqual(reached, 45)
    }

    func testSmallDemandChangesAreIgnoredByTheDeadband() {
        var h = smart()
        h.policy.powerFloor.enabled = false
        h.policy.curve = CurveSettings(source: .highest, points: [CurvePoint(tempC: 0, percent: 0), CurvePoint(tempC: 100, percent: 100)],
                                       emaAlpha: 1, fallHysteresisC: 0)
        _ = h.step(to: 0, temps: temps(50, at: 0))                               // 50 %
        let goal = h.step(to: 1, temps: temps(50, at: 1)).directive(forFan: 0)?.goalRPM
        XCTAssertEqual(goal, RPMMath.rpm(forPercent: 50, limits: TestFans.leftLimits))
        XCTAssertEqual(h.step(to: 2, temps: temps(51, at: 2)).directive(forFan: 0)?.goalRPM, goal, "51 %: inside 1.5 %")
        XCTAssertEqual(h.step(to: 3, temps: temps(49, at: 3)).directive(forFan: 0)?.goalRPM, goal, "49 %")
        XCTAssertNotEqual(h.step(to: 4, temps: temps(52, at: 4)).directive(forFan: 0)?.goalRPM, goal, "52 %: a real change")
    }

    /// While another term decides (a warm battery at 100 %), the trim's integral does not wind up.
    func testTheTrimDoesNotWindUpWhileTheBatteryDecides() {
        var h = smart()
        h.policy.powerFloor.dangerC = 0
        // A curve that stays out of it at 78 C.
        h.policy.curve.points = [CurvePoint(tempC: 90, percent: 0), CurvePoint(tempC: 100, percent: 100)]
        h.powerW = 13.5
        var out: ControllerOutput?
        for t in 0...600 { out = h.step(to: Double(t), temps: temps(78, at: Double(t), battery: 40)) }
        XCTAssertEqual(out?.driver(forFan: 0), .battery(tempC: 40))
        XCTAssertEqual(out?.powerFloorPercent ?? 0, 55 + 12, accuracy: 0.01, "baseline plus P only")
        // The battery cools: the thermal term decides and its integral starts to work.
        for t in 601...700 { out = h.step(to: Double(t), temps: temps(78, at: Double(t), battery: 25)) }
        XCTAssertGreaterThan(out?.powerFloorPercent ?? 0, 67.5)
        guard case .thermal? = out?.driver(forFan: 0) else { return XCTFail("\(String(describing: out?.driver(forFan: 0)))") }
    }

    /// A pack warming while it charges asks before it reaches the start temperature.
    func testBatteryLookaheadActsEarlierOnARisingPack() {
        func run(lookahead: Double) -> Double? {
            var h = smart()
            h.policy.battery.lookaheadSeconds = lookahead
            h.powerW = 3
            var out: ControllerOutput?
            for t in 0...600 {
                let c = 27 + 0.0045 * Double(t)                        // 0.27 C per minute: 29.7 C at the end
                out = h.step(to: Double(t), temps: temps(40, at: Double(t), battery: c))
            }
            return out?.batteryPercent
        }
        XCTAssertNil(run(lookahead: 0), "29.7 C is below the 30 C start")
        let ahead = run(lookahead: 120) ?? 0
        // Slope 0.0045 C/s x 120 s = +0.54 C (the 3 min average has nearly caught up): ~30.2 C, ~7 %.
        XCTAssertGreaterThan(ahead, 3)
        XCTAssertLessThan(ahead, 12)
    }
}
