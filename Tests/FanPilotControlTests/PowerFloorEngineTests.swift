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

    func testTheHoldEndsEarlyOnceTheChipHasCooledButNotWhileItIsWarm() {
        var e = PowerFloorEngine()
        XCTAssertEqual(e.evaluate(powerW: 33, settings: defaults, now: 0, hotC: 90), 100)
        XCTAssertEqual(e.evaluate(powerW: 33, settings: defaults, now: 1, hotC: 92), 100)
        // Load pauses while still warm: the hold keeps the fans up.
        for t in 2..<60 {
            XCTAssertEqual(e.evaluate(powerW: 1, settings: defaults, now: Double(t), hotC: 70), 100, "t=\(t)")
        }
        // The chip cools below 55 C: the hold ends at once, long before 300 s.
        XCTAssertNil(e.evaluate(powerW: 1, settings: defaults, now: 60, hotC: 50))
        // Load comes back: the floor rises again immediately.
        e = PowerFloorEngine()
        XCTAssertEqual(e.evaluate(powerW: 33, settings: defaults, now: 0, hotC: 50), 100, "a cool chip never blocks the rise")
    }

    func testWithoutATemperatureOrWithTheEarlyEndOffTheHoldIsTimeBased() {
        var off = defaults
        off.holdReleaseBelowC = 0
        for (settings, hot) in [(defaults, nil), (off, 40.0)] as [(PowerFloorSettings, Double?)] {
            var e = PowerFloorEngine()
            _ = e.evaluate(powerW: 33, settings: settings, now: 0, hotC: hot)
            _ = e.evaluate(powerW: 33, settings: settings, now: 1, hotC: hot)
            XCTAssertEqual(e.evaluate(powerW: 1, settings: settings, now: 200, hotC: hot), 100)
            XCTAssertNil(e.evaluate(powerW: 1, settings: settings, now: 400, hotC: hot))
        }
    }

    func testHoldReleaseSettingDecodesWithADefaultAndClamps() throws {
        let old = try JSONDecoder().decode(PowerFloorSettings.self, from: Data(#"{"startW":6,"fullW":10}"#.utf8))
        XCTAssertEqual(old.holdReleaseBelowC, 55)
        var s = defaults
        s.holdReleaseBelowC = 500
        XCTAssertEqual(s.normalized().holdReleaseBelowC, 90)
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
