import XCTest
import FanPilotKit
@testable import FanPilotControl

/// `Policy.maxAutoPercent` caps the combined Boost/Curve/Target/Smart Cooling demand, except in an
/// emergency; Manual and Max are explicit choices and are not capped.
final class AutoCapTests: XCTestCase {
    private let cap = 60.0
    private var capRPM: Double { 1350 + cap / 100 * 3999 }      // left fan

    private func capped(_ mode: ControlMode) -> Policy {
        var p = policy(mode: mode, boost: makeBoost([makeRule(60, 100)], up: 1, down: 1))
        p.curve = CurveSettings(points: [CurvePoint(tempC: 0, percent: 100), CurvePoint(tempC: 100, percent: 100)], emaAlpha: 1)
        p.targetTempC = 60
        p.maxAutoPercent = cap
        return p
    }

    private func run(_ h: inout Harness, temp: Double, seconds: Int = 12) -> ControllerOutput {
        var out = h.step(to: 0, temp: temp)
        for t in 1...seconds { out = h.step(to: Double(t), temp: temp) }
        return out
    }

    func testCapAppliesToBoostCurveAndTarget() {
        for mode in [ControlMode.boost, .curve, .target] {
            var h = Harness(policy: capped(mode), fans: TestFans.inputs(actual: 0))
            let out = run(&h, temp: 80)
            XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(RPMMath.rpm(forPercent: cap, limits: TestFans.leftLimits)), "\(mode)")
            XCTAssertEqual(out.directive(forFan: 0)?.goalRPM ?? 0, capRPM, accuracy: 1, "\(mode)")
        }
    }

    func testCapAppliesToBatteryAndFeedforwardDemand() {
        var p = capped(.curve)
        p.curve = CurveSettings(points: [CurvePoint(tempC: 0, percent: 10), CurvePoint(tempC: 100, percent: 10)], emaAlpha: 1)
        p.battery = BatterySettings(enabled: true, startC: 35, fullC: 40, maxPercent: 100)
        var h = Harness(policy: p, fans: TestFans.inputs(actual: 0))
        h.batteryC = 50
        let battery = run(&h, temp: 40)
        XCTAssertEqual(battery.batteryPercent ?? 0, 100, accuracy: 1e-9)
        XCTAssertEqual(battery.directive(forFan: 0)?.goalRPM ?? 0, capRPM, accuracy: 1)

        p.battery.enabled = false
        p.feedforward = FeedforwardSettings(enabled: true, deadbandW: 1, percentPerWatt: 20, maxPercent: 100)
        var f = Harness(policy: p, fans: TestFans.inputs(actual: 0))
        f.powerW = 5
        var out = f.step(to: 0, temp: 40)
        for t in 1...20 { out = f.step(to: Double(t), temp: 40) }
        f.powerW = 60
        for t in 21...30 {
            out = f.step(to: Double(t), temp: 40)
            XCTAssertLessThanOrEqual(out.directive(forFan: 0)?.goalRPM ?? 0, capRPM + 1)
        }
        XCTAssertGreaterThan(out.feedforwardPercent ?? 0, cap, "the demand itself exceeds the cap")
        XCTAssertEqual(out.directive(forFan: 0)?.goalRPM ?? 0, capRPM, accuracy: 1)
    }

    func testEmergencyBypassesTheCap() {
        for mode in [ControlMode.boost, .curve, .target] {
            var h = Harness(policy: capped(mode), fans: TestFans.inputs(actual: 0))
            let out = run(&h, temp: 92)
            XCTAssertTrue(out.emergency)
            XCTAssertEqual(out.directive(forFan: 0)?.command, .rpm(5349), "\(mode)")
        }
    }

    func testManualAndMaxAreNotCapped() {
        var p = capped(.max)
        var h = Harness(policy: p, fans: TestFans.inputs(actual: 0))
        XCTAssertEqual(run(&h, temp: 40).directive(forFan: 0)?.command, .rpm(5349))
        p.setMode(.manual, fanCount: 2)
        p.perFan[0].manualRPM = 5000
        p.linkFans = false
        var m = Harness(policy: p, fans: TestFans.inputs(actual: 0))
        XCTAssertEqual(run(&m, temp: 40).directive(forFan: 0)?.command, .rpm(5000))
    }

    func testTargetEngineDoesNotWindUpAtTheCap() {
        var engine = TargetEngine()
        var out: Double?
        for t in 0..<600 { out = engine.evaluate(targetC: 60, temps: temp(88, at: Double(t)), maxPercent: cap) }
        XCTAssertEqual(out, cap)
        XCTAssertEqual(engine.integral, 0, accuracy: 1e-9, "pinned at the cap: no windup")
        // Cooled below the target: comes back down at once instead of draining a huge integral.
        var cooled: Double?
        for t in 601..<620 { cooled = engine.evaluate(targetC: 60, temps: temp(55, at: Double(t)), maxPercent: cap) }
        XCTAssertLessThan(cooled ?? 100, 30)
    }
}
