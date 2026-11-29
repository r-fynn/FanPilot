import FanPilotKit
import Foundation
import XCTest

final class ControlLivenessTests: XCTestCase {
    // MARK: Stale SoC power

    func testPowerMaxAgeIsTenSecondsOrThreeUpdateIntervals() {
        XCTAssertEqual(PowerFreshness.maxAge(updateInterval: 1), 10)
        XCTAssertEqual(PowerFreshness.maxAge(updateInterval: 5), 15)
    }

    func testStalePowerIsNotPassedToTheController() {
        XCTAssertEqual(PowerFreshness.usable(12.5, readAt: 100, now: 109, updateInterval: 2), 12.5)
        XCTAssertEqual(PowerFreshness.usable(12.5, readAt: 100, now: 110, updateInterval: 2), 12.5)
        XCTAssertNil(PowerFreshness.usable(12.5, readAt: 100, now: 110.5, updateInterval: 2), "older than 10 s: nil")
        XCTAssertEqual(PowerFreshness.usable(12.5, readAt: 100, now: 114, updateInterval: 5), 12.5, "3 x 5 s allows 15 s")
        XCTAssertNil(PowerFreshness.usable(12.5, readAt: nil, now: 100, updateInterval: 1), "never read: nil")
        XCTAssertNil(PowerFreshness.usable(Double?.none, readAt: 100, now: 100, updateInterval: 1))
    }

    // MARK: Lease renewal follows control progress

    func testStaleLimitIsFifteenSecondsOrThreeTicksPlusFive() {
        XCTAssertEqual(ControlProgress.staleLimit(tickInterval: 1), 15)
        XCTAssertEqual(ControlProgress.staleLimit(tickInterval: 5), 20)
    }

    func testHeartbeatSkipsRenewalWhenTheControlTickIsStale() {
        let progress = ControlProgress(tickInterval: 1)
        XCTAssertTrue(progress.allowsLeaseRenewal(now: 0), "no tick yet: nothing was sent, nothing to keep alive")
        progress.record(now: 100)
        XCTAssertTrue(progress.allowsLeaseRenewal(now: 101))
        XCTAssertTrue(progress.allowsLeaseRenewal(now: 115))
        XCTAssertFalse(progress.allowsLeaseRenewal(now: 115.5), "a wedged control loop lets its leases lapse")
        progress.record(now: 116)
        XCTAssertTrue(progress.allowsLeaseRenewal(now: 117), "renewal resumes with the next completed tick")
    }

    func testControlProgressIsSafeAcrossThreads() {
        let progress = ControlProgress()
        DispatchQueue.concurrentPerform(iterations: 1000) { i in
            if i % 2 == 0 { progress.record(now: Double(i)) } else { _ = progress.allowsLeaseRenewal(now: Double(i)) }
        }
        progress.record(now: 5)
        XCTAssertTrue(progress.allowsLeaseRenewal(now: 6))
    }
}
