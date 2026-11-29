import XCTest
import FanPilotKit
@testable import FanPilotControl

/// Smart Cooling's thermal term: power baseline, temperature trim, danger rule.
final class ThermalEngineTests: XCTestCase {
    private let defaults = PowerFloorSettings()

    /// Baseline only: trim off, so the output is the piecewise-linear map of the averaged power.
    private var baselineOnly: PowerFloorSettings {
        var s = defaults
        s.proportionalGain = 0
        s.integralGain = 0
        s.dangerC = 0
        return s
    }

    func testBaselineFollowsThePoints() {
        let points = defaults.normalized().points
        for (w, expected) in [(0.0, 0.0), (6, 0), (8, 20), (10, 40), (13.5, 55), (17, 70), (19, 85), (21, 100), (40, 100)] {
            XCTAssertEqual(ThermalEngine.percent(atWatts: w, sortedPoints: points), expected, accuracy: 1e-9, "\(w) W")
        }
        var e = ThermalEngine()
        // Steady power from the first sample: the average is the power itself.
        let out = e.evaluate(powerW: 17, highestC: 75, sampledAt: 0, settings: baselineOnly, now: 0)
        XCTAssertEqual(out.percent ?? 0, 70, accuracy: 1e-9)
        XCTAssertEqual(out.baselinePercent ?? 0, 70, accuracy: 1e-9)
    }

    /// A 10 s jump from 6 to 10 W (the old floor's 0 -> 100 % range) moves the 20 s average only
    /// part of the way: well under the old 100 %, and back down within a minute, no hold.
    func testAShortBlipDoesNotAskForFullSpeedOrHold() {
        var e = ThermalEngine()
        var peak = 0.0
        for t in 0..<30 { _ = e.evaluate(powerW: 6, highestC: 60, sampledAt: Double(t), settings: baselineOnly, now: Double(t)) }
        for t in 30..<40 {
            peak = max(peak, e.evaluate(powerW: 10, highestC: 60, sampledAt: Double(t), settings: baselineOnly, now: Double(t)).percent ?? 0)
        }
        XCTAssertLessThan(peak, 40 * (1 - exp(-10.0 / 20)) + 0.5, "about 16 %, never 100 %")
        var last: Double?
        for t in 40..<130 { last = e.evaluate(powerW: 6, highestC: 60, sampledAt: Double(t), settings: baselineOnly, now: Double(t)).percent }
        XCTAssertLessThan(last ?? 0, 1, "glides back to nothing: no 300 s hold")
    }

    func testTrimRaisesAboveTheTargetAndLowersBelow() {
        var hot = ThermalEngine(), cool = ThermalEngine(), even = ThermalEngine()
        var s = defaults
        s.dangerC = 0
        let h = hot.evaluate(powerW: 13.5, highestC: 78, sampledAt: 0, settings: s, now: 0)
        let c = cool.evaluate(powerW: 13.5, highestC: 72, sampledAt: 0, settings: s, now: 0)
        let n = even.evaluate(powerW: 13.5, highestC: 75, sampledAt: 0, settings: s, now: 0)
        XCTAssertEqual(n.percent ?? 0, 55, accuracy: 1e-9, "at the target: the baseline")
        XCTAssertEqual(h.trimPercent, 12, accuracy: 1e-9, "4 % per degree above")
        XCTAssertEqual(c.trimPercent, -12, accuracy: 1e-9)
        XCTAssertEqual(h.percent ?? 0, 67, accuracy: 1e-9)
        XCTAssertEqual(c.percent ?? 0, 43, accuracy: 1e-9)
        // Sustained 3 C over: the integral keeps adding, up to the +40 % bound.
        var last = h
        for t in 1...3000 { last = hot.evaluate(powerW: 13.5, highestC: 78, sampledAt: Double(t), settings: s, now: Double(t)) }
        XCTAssertEqual(last.trimPercent, 40, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(hot.integral, 40)
        // A very cool chip: the trim stops at -20 %.
        XCTAssertEqual(cool.evaluate(powerW: 13.5, highestC: 40, sampledAt: 1, settings: s, now: 1).trimPercent, -20, accuracy: 1e-9)
    }

    func testAFrozenGateStopsTheIntegral() {
        var e = ThermalEngine()
        var s = defaults
        s.dangerC = 0
        for t in 0...100 {
            _ = e.evaluate(powerW: 13.5, highestC: 78, sampledAt: Double(t), settings: s, now: Double(t), gate: .frozen)
        }
        XCTAssertEqual(e.integral, 0, "another term decided, or the output was saturated: no windup")
        _ = e.evaluate(powerW: 13.5, highestC: 78, sampledAt: 101, settings: s, now: 101, gate: IntegralGate(up: true, down: false))
        XCTAssertGreaterThan(e.integral, 0)
        let before = e.integral
        for t in 102...110 {
            _ = e.evaluate(powerW: 13.5, highestC: 60, sampledAt: Double(t), settings: s, now: Double(t),
                           gate: IntegralGate(up: true, down: false))
        }
        XCTAssertEqual(e.integral, before, "a cool chip with the output at 0 % does not wind the integral down")
    }

    /// The trim's temperature falls only once the reading is 1.5 C below the level it settled on.
    func testFallHysteresis() {
        var e = ThermalEngine()
        var s = defaults
        s.emaAlpha = 1
        s.integralGain = 0
        s.dangerC = 0
        XCTAssertEqual(e.evaluate(powerW: 13.5, highestC: 77, sampledAt: 0, settings: s, now: 0).tempC, 77)
        XCTAssertEqual(e.evaluate(powerW: 13.5, highestC: 75.8, sampledAt: 1, settings: s, now: 1).tempC, 77, "1.2 C down: held")
        XCTAssertEqual(e.evaluate(powerW: 13.5, highestC: 75.4, sampledAt: 2, settings: s, now: 2).tempC, 75.4, "1.6 C down: follows")
        XCTAssertEqual(e.evaluate(powerW: 13.5, highestC: 75.6, sampledAt: 3, settings: s, now: 3).tempC, 75.6, "rises at once")
    }

    func testDangerNeedsTheLevelAndARise() {
        var s = defaults
        s.emaAlpha = 1
        var rising = ThermalEngine()
        var flags: [Bool] = []
        for (t, c) in [76.0, 76.6, 77.2, 77.8, 78.4, 79.0].enumerated() {
            flags.append(rising.evaluate(powerW: 13.5, highestC: c, sampledAt: Double(t), settings: s, now: Double(t)).danger)
        }
        XCTAssertEqual(flags, [false, false, false, false, true, true])

        var flat = ThermalEngine()
        var any = false
        var jittery = defaults                                     // default smoothing
        jittery.dangerC = 78
        for t in 0..<40 {
            let c = 80 + (t % 2 == 0 ? 1.0 : -1.0)                 // +-1 C jitter around a flat 80 C
            let out = flat.evaluate(powerW: 13.5, highestC: c, sampledAt: Double(t), settings: jittery, now: Double(t))
            if t >= 10 { any = any || out.danger }                 // after the smoothing has settled
        }
        XCTAssertFalse(any, "hot but not rising: the trim handles it")

        s.dangerC = 0
        var off = ThermalEngine()
        for (t, c) in [76.0, 77, 78, 79, 80, 81].enumerated() {
            XCTAssertFalse(off.evaluate(powerW: 13.5, highestC: c, sampledAt: Double(t), settings: s, now: Double(t)).danger)
        }
    }

    func testNoPowerOrDisabledGivesNothingAndResets() {
        for bad in [nil, Double.nan, -1] as [Double?] {
            var e = ThermalEngine()
            XCTAssertNotNil(e.evaluate(powerW: 20, highestC: 75, sampledAt: 0, settings: defaults, now: 0).percent)
            XCTAssertNil(e.evaluate(powerW: bad, highestC: 75, sampledAt: 1, settings: defaults, now: 1).percent)
            XCTAssertNil(e.averageW)
        }
        var e = ThermalEngine()
        var off = defaults
        off.enabled = false
        XCTAssertNil(e.evaluate(powerW: 40, highestC: 90, sampledAt: 0, settings: off, now: 0).percent)
    }

    func testAStaleChipTemperatureDropsTheTrimButKeepsTheBaseline() {
        var e = ThermalEngine()
        var s = defaults
        s.dangerC = 0
        _ = e.evaluate(powerW: 13.5, highestC: 80, sampledAt: 0, settings: s, now: 0)
        XCTAssertEqual(e.evaluate(powerW: 13.5, highestC: nil, sampledAt: 5, settings: s, now: 5).trimPercent, 20, accuracy: 1e-9,
                       "a short gap keeps the last trim")
        let stale = e.evaluate(powerW: 13.5, highestC: nil, sampledAt: 10, settings: s, now: 10)
        XCTAssertEqual(stale.trimPercent, 0)
        XCTAssertEqual(stale.percent ?? 0, 55, accuracy: 1e-6)
    }
}
