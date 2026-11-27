import XCTest
import FanPilotKit
@testable import FanPilotControl

final class ReplayTests: XCTestCase {
    /// 60 s idle at 5 W, 300 s at 33 W / 85 C, 600 s idle again. 85 C is below the emergency line (90 C), so
    /// the speed comes from the power floor and the ramps, not the emergency bypass. The default curve asks
    /// for about 13 % at 50 C, so a trace that must show a release idles at 40 C instead.
    private func trace(idleC: Double = 50) -> [ReplaySample] {
        (0..<960).map { t in
            let loaded = (60..<360).contains(t)
            return ReplaySample(t: Double(t), hotSetC: loaded ? 85 : idleC, highestCPUC: loaded ? 85 : idleC,
                                socW: loaded ? 33 : 5)
        }
    }

    func testDefaultPolicyReachesFullQuicklyAndNeverReleases() {
        let (steps, s) = Replay.run(samples: trace(), policy: Policy())
        XCTAssertFalse(steps.isEmpty)
        XCTAssertLessThanOrEqual(s.secondsToFullAfterLoad ?? 99, 5)
        XCTAssertEqual(s.releases, 0)
        XCTAssertEqual(s.secondsReleasedWarm, 0)
        XCTAssertEqual(s.secondsReleased, 0)
        XCTAssertEqual(s.durationS, 959)
    }

    func testTheOldBehaviourIsSlowerAndReleases() {
        var old = Policy()
        old.powerFloor.enabled = false
        old.hold.onAdapter = false
        old.boost.engageDelaySeconds = 20
        let new = Replay.run(samples: trace(idleC: 40), policy: Policy()).summary
        let (_, s) = Replay.run(samples: trace(idleC: 40), policy: old)
        XCTAssertGreaterThan(s.secondsToFullAfterLoad ?? .infinity, new.secondsToFullAfterLoad ?? 0)
        XCTAssertEqual(new.releases, 0)
        XCTAssertGreaterThanOrEqual(s.releases, 1)
    }

    func testHonourIdleStopLeavesTheFansAlone() {
        let stopped = (0..<30).map { ReplaySample(t: Double($0), hotSetC: 40, highestCPUC: 40, socW: 5, idleStopped: true) }
        let honoured = Replay.run(samples: stopped, policy: Policy(), honourIdleStop: true)
        XCTAssertTrue(honoured.steps.allSatisfy { $0.percent == nil && $0.driver == .idleStopped })
        let ignored = Replay.run(samples: stopped, policy: Policy())
        XCTAssertTrue(ignored.steps.allSatisfy { $0.driver == .hold })
    }

    func testOnBatteryTheFansAreNotHeld() {
        let quiet = (0..<60).map { ReplaySample(t: Double($0), hotSetC: 40, highestCPUC: 40, socW: 5) }
        let (_, s) = Replay.run(samples: quiet, policy: Policy(), powerSource: .battery)
        XCTAssertEqual(s.secondsReleased, 59, "one tick per second up to the last sample")
    }

    // MARK: CSV

    private let header = "t,elapsed,hotset,highestCPU,averageCPU,gpu_max,battery_max,TCMb,TVD0,fan_rpm_mean,fan_pct_mean,fan_rpms,fan_modes,soc,cpu,gpu,ane,dram,system"

    func testParseBenchCSV() throws {
        let text = """
        \(header)
        1795801952.934,0.007,77.7,50.4,50.1,67.0,29,,,0.0,-42.0,0;0,3;3,34.2,1.1,31.3,0,1.7,83.3
        1795801955.707,2.78,82.1,64.3,59.5,77.6,29.1,,,2300.5,-40,2300;2300,0;0,40.7,7.0,31.6,0,1.9,89.9
        """
        let samples = try Replay.parseBenchCSV(text)
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples[0].t, 1795801952.934, accuracy: 0.0001)
        XCTAssertEqual(samples[0].hotSetC, 77.7)
        XCTAssertEqual(samples[0].highestCPUC, 50.4)
        XCTAssertEqual(samples[0].batteryC, 29)
        XCTAssertEqual(samples[0].socW, 34.2)
        XCTAssertEqual(samples[0].fanRPM, 0)
        XCTAssertTrue(samples[0].idleStopped)
        XCTAssertFalse(samples[1].idleStopped)
        XCTAssertEqual(samples[1].fanRPM, 2300.5)
    }

    func testEmptyCellsBecomeNil() throws {
        let text = """
        \(header)
        10.0,0,,,,,,,,,,,,,,,,,
        """
        let s = try XCTUnwrap(Replay.parseBenchCSV(text).first)
        XCTAssertEqual(s.t, 10)
        XCTAssertNil(s.hotSetC)
        XCTAssertNil(s.highestCPUC)
        XCTAssertNil(s.batteryC)
        XCTAssertNil(s.socW)
        XCTAssertNil(s.fanRPM)
        XCTAssertFalse(s.idleStopped)
    }

    func testMissingRequiredColumnThrows() {
        let text = "t,hotset,highestCPU\n1,70,50\n"
        XCTAssertThrowsError(try Replay.parseBenchCSV(text)) {
            XCTAssertEqual($0 as? ReplayError, .missingColumn("soc"))
        }
        XCTAssertThrowsError(try Replay.parseBenchCSV(""))
    }
}
