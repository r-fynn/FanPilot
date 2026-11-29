import XCTest
import FanPilotKit
@testable import FanPilotControl

/// Lost inputs, emergencies, the engage delay, the hand-back to System and the drivers.
final class ControllerSafetyTests: XCTestCase {
    private let tp04 = "smc:Tp04"

    /// Temperatures where `bound` (if given) reads `boundC`, another sensor reads 50 C and the
    /// battery `batteryC`.
    private func temps(at t: TimeInterval, bound boundC: Double?, batteryC: Double? = 38,
                       hot: Double? = 50) -> TemperatureInputs {
        var sensors = ["smc:TB0T": batteryC ?? 30, "smc:Ta00": 50.0]
        if let boundC { sensors[tp04] = boundC }
        return TemperatureInputs(sampledAt: t, computerAverage: 50, highest: hot, averageCPU: hot, highestCPU: hot,
                                 hotSetMax: hot, battery: batteryC, sensors: sensors)
    }

    private func curvePolicy(source: SensorSelector) -> Policy {
        var p = policy(mode: .curve)
        p.curve = CurveSettings(source: source, points: [CurvePoint(tempC: 40, percent: 0), CurvePoint(tempC: 80, percent: 100)],
                                emaAlpha: 1)
        p.hold.onAdapter = false
        return p
    }

    // MARK: 1. Lost mode input

    /// The mode's sensor is gone but the battery's is not: a warm battery keeps its demand (it has
    /// its own valid reading), and the fans go back to the system once it stops asking.
    func testCurveWhoseSensorVanishedKeepsTheBatteryDemandThenReleases() {
        var h = Harness(policy: curvePolicy(source: .sensor(tp04)), fans: TestFans.inputs(actual: 2000))
        for t in 0...30 { h.step(to: Double(t), temps: temps(at: Double(t), bound: 60)) }
        XCTAssertNotEqual(h.step(to: 31, temps: temps(at: 31, bound: 60)).directive(forFan: 0)?.command, .auto)

        // Tp04 disappears; everything else (battery 38 C included) keeps reporting.
        var last: ControllerOutput?
        for t in 32...200 { last = h.step(to: Double(t), temps: temps(at: Double(t), bound: nil)) }
        XCTAssertEqual(last?.driver(forFan: 0), .battery(tempC: 38))
        XCTAssertEqual(last?.directives.map(\.command), [.rpm(TestFans.leftLimits.max), .rpm(TestFans.rightLimits.max)],
                       "38 C is past the default 33 C full point")
        // The battery cools below its start: nothing asks, the input is lost, back to the system.
        var released: TimeInterval?
        for t in 201...500 {
            let out = h.step(to: Double(t), temps: temps(at: Double(t), bound: nil, batteryC: 25))
            last = out
            if released == nil, out.directives.allSatisfy({ $0.command == .auto }) { released = Double(t) }
        }
        XCTAssertNotNil(released)
        XCTAssertEqual(last?.directives.map(\.command), [.auto, .auto], "and they stay with the system")
        XCTAssertEqual(last?.driver(forFan: 0), .lost)
    }

    func testTargetWithoutAHotSetTemperatureIsReleased() {
        var p = policy(mode: .target)
        p.targetTempC = 70
        var h = Harness(policy: p, fans: TestFans.inputs(actual: 2000))
        for t in 0...40 { h.step(to: Double(t), temps: temps(at: Double(t), bound: 60, hot: 85)) }
        XCTAssertNotEqual(h.step(to: 41, temps: temps(at: 41, bound: 60, hot: 85)).directive(forFan: 0)?.command, .auto)
        var last: ControllerOutput?
        // A cool battery: nothing else asks once the hot set is gone.
        for t in 42...300 { last = h.step(to: Double(t), temps: temps(at: Double(t), bound: 60, batteryC: 25, hot: nil)) }
        XCTAssertEqual(last?.directives.map(\.command), [.auto, .auto])
        XCTAssertEqual(last?.driver(forFan: 0), .lost)
    }

    func testBoostFanWhoseRulesAllLostTheirSensorIsReleased() {
        var h = Harness(policy: policy(mode: .boost, boost: makeBoost([makeRule(55, 60, sensor: .sensor(tp04))])),
                        fans: TestFans.inputs(actual: 2000))
        for t in 0...20 { h.step(to: Double(t), temps: temps(at: Double(t), bound: 60)) }
        var last: ControllerOutput?
        for t in 21...300 { last = h.step(to: Double(t), temps: temps(at: Double(t), bound: nil, batteryC: 25)) }
        XCTAssertEqual(last?.directives.map(\.command), [.auto, .auto])
        XCTAssertEqual(last?.driver(forFan: 0), .lost)
    }

    func testWantingNothingStillLetsTheBatteryDecide() {
        // The curve's sensor is there and asks for 0 %: that is "nothing wanted", not "lost".
        var h = Harness(policy: curvePolicy(source: .sensor(tp04)), fans: TestFans.inputs(actual: 2000))
        var last: ControllerOutput?
        for t in 0...60 { last = h.step(to: Double(t), temps: temps(at: Double(t), bound: 35)) }
        guard case .rpm? = last?.directive(forFan: 0)?.command else { return XCTFail("battery should hold the fan") }
        XCTAssertEqual(last?.driver(forFan: 0), .battery(tempC: 38))
    }

    // MARK: 3. Emergency

    func testEmergencyMeansFullSpeedForEveryDemandDrivenFan() {
        var p = curvePolicy(source: .highestCPU)
        p.maxAutoPercent = 60
        var h = Harness(policy: p, fans: TestFans.inputs(actual: 2000))
        for t in 0...20 { h.step(to: Double(t), temp: 50) }                   // curve 25 %
        let out = h.step(to: 21, temp: 91)                                    // >= 95 - 5
        XCTAssertTrue(out.emergency)
        XCTAssertEqual(out.directives.map(\.command), [.rpm(5349), .rpm(5777)], "100 %, past the ceiling, no ramp")
        XCTAssertEqual(out.driver(forFan: 1), .emergency(tempC: 91))
    }

    func testEmergencyHasHysteresis() {
        var h = Harness(policy: curvePolicy(source: .highestCPU), fans: TestFans.inputs(actual: 2000))
        XCTAssertFalse(h.step(to: 0, temp: 89.9).emergency)
        XCTAssertTrue(h.step(to: 1, temp: 90).emergency, "enters at failsafe - 5")
        XCTAssertTrue(h.step(to: 2, temp: 88).emergency, "stays on inside the band")
        XCTAssertTrue(h.step(to: 3, temp: 87).emergency)
        XCTAssertFalse(h.step(to: 4, temp: 86.9).emergency, "leaves only below failsafe - 8")
        XCTAssertFalse(h.step(to: 5, temp: 89).emergency, "and needs the entry threshold again")
    }

    func testHeldBackCommandsGoOutRightAfterTheHelpersFailsafeClears() {
        // While the helper's failsafe is active the app sends nothing but re-flags every speed command
        // (AppModel.controlTick). The first tick after it clears must send.
        var h = Harness(policy: curvePolicy(source: .highestCPU), fans: TestFans.inputs(actual: 2000))
        for t in 0...10 {
            let out = h.step(to: Double(t), temp: 92)
            for d in out.commandsToSend where d.command != .auto { h.controller.markNeedsResend(fan: d.fanIndex) }
        }
        let first = h.step(to: 11, temp: 85)                                 // emergency over, ramp down begins
        XCTAssertEqual(first.commandsToSend.map(\.fanIndex), [0, 1])
        guard case .rpm(let rpm)? = first.directive(forFan: 0)?.command else { return XCTFail() }
        XCTAssertGreaterThan(rpm, 5000, "from maximum the speed comes down through the ramp")
    }

    // MARK: 7. Engage delay

    private func engagePolicy() -> Policy {
        var p = curvePolicy(source: .highestCPU)
        p.boost = makeBoost(BoostSettings.defaultRules, engage: 20)
        p.battery.enabled = false
        return p
    }

    func testShortBurstsDoNotTakeOver() {
        var h = Harness(policy: engagePolicy(), fans: TestFans.inputs(actual: 2000))
        for t in 0..<15 {
            XCTAssertEqual(h.step(to: Double(t), temp: 70).directives.map(\.command), [.auto, .auto], "t=\(t)")
        }
        for t in 15...60 {
            XCTAssertEqual(h.step(to: Double(t), temp: 35).directives.map(\.command), [.auto, .auto], "t=\(t)")
        }
        // A second short burst starts the clock again.
        for t in 61..<75 {
            XCTAssertEqual(h.step(to: Double(t), temp: 70).directives.map(\.command), [.auto, .auto], "t=\(t)")
        }
    }

    func testSustainedDemandTakesOverAfterTheDelay() {
        var h = Harness(policy: engagePolicy(), fans: TestFans.inputs(actual: 2000))
        var first: Int?
        for t in 0...40 where first == nil {
            if case .rpm(let rpm)? = h.step(to: Double(t), temp: 70).directive(forFan: 0)?.command {
                first = t
                XCTAssertEqual(rpm, 2000, accuracy: 1, "starts where the system had the fan")
            }
        }
        XCTAssertEqual(first, 20)
    }

    func testEmergencyBypassesTheEngageDelay() {
        var h = Harness(policy: engagePolicy(), fans: TestFans.inputs(actual: 2000))
        XCTAssertEqual(h.step(to: 0, temp: 92).directives.map(\.command), [.rpm(5349), .rpm(5777)])
    }

    func testAHeldFanIsNotDelayedAgain() {
        var h = Harness(policy: engagePolicy(), fans: TestFans.inputs(actual: 2000))
        for t in 0...30 { h.step(to: Double(t), temp: 70) }
        // Demand drops briefly (inside the release delay) and comes back: no new 20 s wait.
        for t in 31...35 { h.step(to: Double(t), temp: 35) }
        guard case .rpm? = h.step(to: 36, temp: 70).directive(forFan: 0)?.command else { return XCTFail() }
    }

    func testManualAndMaxTakeOverAtOnce() {
        var p = engagePolicy()
        p.setMode(.max, fanCount: 2)
        var h = Harness(policy: p, fans: TestFans.inputs(actual: 2000))
        guard case .rpm? = h.step(to: 0, temp: 50).directive(forFan: 0)?.command else { return XCTFail() }
    }

    // MARK: 8. Hand-back to System

    func testSwitchingToAutoEasesTheFanDownBeforeReleasing() {
        var h = Harness(policy: policy(mode: .max), fans: TestFans.inputs(actual: 2000))
        h.settled(temp: 50)
        h.policy.setMode(.auto, fanCount: 2)
        var previous = 5349.0
        var releasedAt: Int?
        for t in 1...20 where releasedAt == nil {
            switch h.step(to: Double(t), temp: 50).directive(forFan: 0)!.command {
            case .rpm(let rpm):
                XCTAssertLessThanOrEqual(rpm, previous, "t=\(t)")
                previous = rpm
            case .auto:
                releasedAt = t
                XCTAssertEqual(previous, 1350, accuracy: 1, "released from the minimum, not at speed")
            }
        }
        XCTAssertEqual(Double(releasedAt ?? 0), FanController.handBackSeconds, accuracy: 2)
    }

    func testHandBackIsSkippedInAnEmergencyOrWhenBlind() {
        var hot = Harness(policy: policy(mode: .max), fans: TestFans.inputs(actual: 2000))
        hot.settled(temp: 50)
        hot.policy.setMode(.auto, fanCount: 2)
        XCTAssertEqual(hot.step(to: 1, temp: 93).directive(forFan: 0)?.command, .auto)

        var blind = Harness(policy: policy(mode: .max), fans: TestFans.inputs(actual: 2000))
        blind.settled(temp: 50)
        for t in 1...11 { blind.step(to: Double(t), temp: nil) }
        blind.policy.setMode(.auto, fanCount: 2)
        XCTAssertEqual(blind.step(to: 12, temp: nil).directive(forFan: 0)?.command, .auto)
    }

    func testLeavingAutoDuringTheHandBackCarriesOn() {
        var h = Harness(policy: policy(mode: .max), fans: TestFans.inputs(actual: 2000))
        h.settled(temp: 50)
        h.policy.setMode(.auto, fanCount: 2)
        h.step(to: 1, temp: 50)
        guard case .rpm(let mid)? = h.step(to: 2, temp: 50).directive(forFan: 0)?.command else { return XCTFail() }
        h.policy.setMode(.max, fanCount: 2)
        guard case .rpm(let next)? = h.step(to: 3, temp: 50).directive(forFan: 0)?.command else {
            return XCTFail("back to a controlled mode before the release: never via auto")
        }
        XCTAssertLessThanOrEqual(abs(next - mid), (5349 - 1350) / FanController.handBackSeconds + 2,
                                 "carries on from where it was, no jump")
        guard case .rpm(let later)? = h.step(to: 4, temp: 50).directive(forFan: 0)?.command else { return XCTFail() }
        XCTAssertGreaterThan(later, next, "and ramps back up")
    }

    // MARK: 10. Drivers

    func testDriversNameTheWinningTerm() {
        var p = curvePolicy(source: .highestCPU)
        p.maxAutoPercent = 50
        // The battery rule this test was written against (35 -> 42 C up to 60 %), no lookahead.
        p.battery = BatterySettings(startC: 35, fullC: 42, maxPercent: 60, lookaheadSeconds: 0)
        var h = Harness(policy: p, fans: TestFans.inputs(actual: 2000))
        h.batteryC = 41                                                        // ~51 % of 60 -> about 51
        let curveWins = h.step(to: 0, temp: 72)                                // curve 80 %, capped
        XCTAssertEqual(curveWins.driver(forFan: 0), .ceiling(percent: 50))

        p.maxAutoPercent = 100
        h.policy = p
        XCTAssertEqual(h.step(to: 1, temp: 72).driver(forFan: 0), .curve(source: .highestCPU, tempC: 72))

        h.batteryC = 42                                                        // 60 %
        XCTAssertEqual(h.step(to: 2, temp: 50).driver(forFan: 0), .battery(tempC: 42))

        h.batteryC = nil
        XCTAssertEqual(h.step(to: 3, temp: 35).driver(forFan: 0), .idle)

        var boost = Harness(policy: policy(mode: .boost, boost: makeBoost([makeRule(60, 70, id: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!)])))
        XCTAssertEqual(boost.step(to: 0, temp: 65).driver(forFan: 0),
                       .boost(ruleID: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!))

        var ff = curvePolicy(source: .highestCPU)
        ff.feedforward = FeedforwardSettings(deadbandW: 3, maxPercent: 60)
        ff.powerFloor.enabled = false
        var power = Harness(policy: ff, fans: TestFans.inputs(actual: 2000))
        power.powerW = 5
        for t in 0...10 { power.step(to: Double(t), temp: 35) }
        power.powerW = 40
        XCTAssertEqual(power.step(to: 11, temp: 35).driver(forFan: 0), .feedforward(watts: 40))

        var manual = Harness(policy: policy(mode: .manual))
        XCTAssertNil(manual.step(to: 0, temp: 50).driver(forFan: 0), "only demand-driven fans have a driver")
    }
}
