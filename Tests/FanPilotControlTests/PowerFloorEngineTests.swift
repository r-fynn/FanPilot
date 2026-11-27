import XCTest
import FanPilotKit
@testable import FanPilotControl

final class PowerFloorEngineTests: XCTestCase {
    private let defaults = PowerFloorSettings()

    func testNilNaNAndNegativePowerGiveNothingAndReset() {
        for bad in [nil, Double.nan, .infinity, -1] as [Double?] {
            var e = PowerFloorEngine()
            XCTAssertEqual(e.evaluate(powerW: 33, settings: defaults, now: 0), 100)
            XCTAssertNotNil(e.averageW)
            XCTAssertNil(e.evaluate(powerW: bad, settings: defaults, now: 1), "\(String(describing: bad))")
            XCTAssertNil(e.averageW, "state is dropped")
        }
    }

    func testDisabledGivesNothing() {
        var e = PowerFloorEngine()
        var s = defaults
        s.enabled = false
        XCTAssertNil(e.evaluate(powerW: 40, settings: s, now: 0))
        XCTAssertNil(e.averageW)
    }

    func testSteadyPower() {
        var e = PowerFloorEngine()
        for t in 0..<30 { XCTAssertNil(e.evaluate(powerW: 5, settings: defaults, now: Double(t))) }
        var f = PowerFloorEngine()
        var last: Double?
        for t in 0..<30 { last = f.evaluate(powerW: 11, settings: defaults, now: Double(t)) }
        XCTAssertEqual(last ?? 0, 50, accuracy: 0.01)
    }

    func testAStepToHighPowerReachesFullOnTheSecondSample() {
        var e = PowerFloorEngine()
        for t in 0..<10 { XCTAssertNil(e.evaluate(powerW: 7, settings: defaults, now: Double(t))) }
        _ = e.evaluate(powerW: 33, settings: defaults, now: 10)
        XCTAssertEqual(e.evaluate(powerW: 33, settings: defaults, now: 11), 100)
    }

    func testFullSurvivesShortAndLongDropsAndFallsAtTheHoldTime() {
        var e = PowerFloorEngine()
        XCTAssertEqual(e.evaluate(powerW: 33, settings: defaults, now: 0), 100)
        XCTAssertEqual(e.evaluate(powerW: 0, settings: defaults, now: 4), 100, "4 s pause")
        // A single level reached at t = 0 and never again: kept for 299 s, gone at 300 s.
        var f = PowerFloorEngine()
        XCTAssertEqual(f.evaluate(powerW: 11, settings: defaults, now: 0) ?? 0, 50, accuracy: 0.01)
        XCTAssertEqual(f.evaluate(powerW: 0, settings: defaults, now: 299) ?? 0, 50, accuracy: 0.01)
        XCTAssertNil(f.evaluate(powerW: 0, settings: defaults, now: 300))
    }

    func testALongGapCountsAsTenSeconds() {
        var slow = PowerFloorEngine(), reference = PowerFloorEngine()
        _ = slow.evaluate(powerW: 5, settings: defaults, now: 0)
        _ = reference.evaluate(powerW: 5, settings: defaults, now: 0)
        _ = slow.evaluate(powerW: 33, settings: defaults, now: 60)
        _ = reference.evaluate(powerW: 33, settings: defaults, now: 10)
        XCTAssertEqual(slow.averageW, reference.averageW)
    }

    func testMaxPercentCaps() {
        var e = PowerFloorEngine()
        var s = defaults
        s.maxPercent = 60
        XCTAssertEqual(e.evaluate(powerW: 33, settings: s, now: 0), 60)
    }

    func testZeroHoldSecondsFollowsTheRawValue() {
        var e = PowerFloorEngine()
        var s = defaults
        s.holdSeconds = 0
        s.tauS = 0.5
        XCTAssertEqual(e.evaluate(powerW: 33, settings: s, now: 0), 100)
        XCTAssertEqual(e.evaluate(powerW: 11, settings: s, now: 100) ?? 0, 50, accuracy: 0.01)
        XCTAssertNil(e.evaluate(powerW: 2, settings: s, now: 200))
    }
}
