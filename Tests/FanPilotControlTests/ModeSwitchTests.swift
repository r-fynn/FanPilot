import XCTest
import FanPilotKit
@testable import FanPilotControl

/// Switching between FanPilot's own modes must never hand a fan back to macOS (which drops it to
/// its minimum for ~3 s, measured) and must never jump: every switch ramps from the current speed.
final class ModeSwitchTests: XCTestCase {
    private let modes: [ControlMode] = [.manual, .max, .boost, .curve, .target]

    private func makePolicy(_ mode: ControlMode) -> Policy {
        var p = policy(mode: mode, boost: makeBoost([makeRule(60, 100)]), linkFans: false)
        p.curve = CurveSettings(points: [CurvePoint(tempC: 0, percent: 70), CurvePoint(tempC: 100, percent: 70)],
                                emaAlpha: 1)
        p.targetTempC = 60
        for i in 0..<2 { p.perFan[i].manualRPM = 2500 }
        return p
    }

    func testSwitchingBetweenControlledModesNeverReleasesAndNeverJumps() {
        // The ramp times the policy under test uses (not the shipped defaults, which are slower).
        let boost = makePolicy(.manual).boost.normalized()
        for a in modes {
            for b in modes where a != b {
                var h = Harness(policy: makePolicy(a), fans: TestFans.inputs(actual: 5000))
                var last: [Int: Double] = [:]
                func check(_ out: ControllerOutput, t: Int) {
                    for d in out.directives {
                        guard case .rpm(let rpm) = d.command else {
                            return XCTFail("\(a) -> \(b) t=\(t): fan \(d.fanIndex) got \(d.command)")
                        }
                        let span = d.fanIndex == 0 ? 5349.0 - 1350 : 5777.0 - 1350
                        let up = span / boost.rampUpSeconds + 2
                        let down = span / boost.rampDownSeconds + 2
                        if let previous = last[d.fanIndex] {
                            XCTAssertLessThanOrEqual(rpm - previous, up, "\(a) -> \(b) t=\(t) up")
                            XCTAssertLessThanOrEqual(previous - rpm, down, "\(a) -> \(b) t=\(t) down")
                        }
                        last[d.fanIndex] = rpm
                    }
                }
                for t in 0...40 { check(h.step(to: Double(t), temp: 88), t: t) }
                h.policy = makePolicy(b)
                for t in 41...60 { check(h.step(to: Double(t), temp: 88), t: t) }
            }
        }
    }

    /// The reported case: Target at 7800 RPM, then Manual with a stored lower value.
    func testTargetToManualEasesDownInsteadOfDropping() {
        let fan = FanInfo(index: 0, name: "F", minRPM: 2000, maxRPM: 8000, backend: .appleSiliconMd(modeKey: "F0md"))
        var p = policy(mode: .target, fanCount: 1)
        p.targetTempC = 50
        var h = Harness(policy: p, fans: [FanInput(info: fan, actualRPM: 7800)])
        for t in 0...30 { h.step(to: Double(t), temp: 88) }
        h.policy.setMode(.manual, fanCount: 1)
        h.policy.perFan[0].manualRPM = 4900
        guard case .rpm(let first)? = h.step(to: 31, temp: 88).directive(forFan: 0)?.command else { return XCTFail() }
        XCTAssertGreaterThan(first, 7000, "no instant drop to the stored manual value")
        XCTAssertEqual(h.step(to: 60, temp: 88).directive(forFan: 0)?.command, .rpm(4900))
    }
}
