import XCTest
import FanPilotKit
@testable import FanPilotControl

final class FeedforwardEngineTests: XCTestCase {
    /// The engine's behavior is tested with the original, more eager tuning (3 W deadband, 60 %
    /// cap); the shipped defaults are calmer (`testCalmerDefaultsIgnoreAnLLMSizedStep`).
    private static let eager = FeedforwardSettings(deadbandW: 3, maxPercent: 60)
    private let s = FeedforwardEngineTests.eager

    /// Steady 5 W for 10 s, then `watts` at t = 11; returns the engine and that first output.
    private func stepped(to watts: Double, settings: FeedforwardSettings = FeedforwardEngineTests.eager)
        -> (engine: FeedforwardEngine, first: Double?) {
        var engine = FeedforwardEngine()
        for t in 0...10 { _ = engine.evaluate(powerW: 5, settings: settings, now: Double(t)) }
        let first = engine.evaluate(powerW: watts, settings: settings, now: 11)
        return (engine, first)
    }

    func testSteadyPowerDemandsNothing() {
        var engine = FeedforwardEngine()
        for t in 0..<120 { XCTAssertNil(engine.evaluate(powerW: 20, settings: s, now: Double(t))) }
    }

    func testCalmerDefaultsIgnoreSmallStepsAndCapLow() {
        let calm = FeedforwardSettings()
        var small = FeedforwardEngine()
        for t in 0...10 { _ = small.evaluate(powerW: 5, settings: calm, now: Double(t)) }
        // A 7 W swing (token generation flickering) stays inside the 8 W deadband.
        XCTAssertNil(small.evaluate(powerW: 12, settings: calm, now: 11))
        XCTAssertNil(small.evaluate(powerW: 12, settings: calm, now: 12))

        var (big, _) = stepped(to: 200, settings: calm)
        XCTAssertEqual(big.evaluate(powerW: 200, settings: calm, now: 12) ?? 0, 30, accuracy: 1e-9, "capped at 30 %")
    }

    func testFirstSampleOnlySeeds() {
        var engine = FeedforwardEngine()
        XCTAssertNil(engine.evaluate(powerW: 40, settings: s, now: 0))
        XCTAssertEqual(engine.fastW, 40)
        XCTAssertEqual(engine.slowW, 40)
    }

    func testAPowerStepDemandsALotThenFades() {
        var (engine, first) = stepped(to: 35)
        XCTAssertNotNil(first)
        var peak = first ?? 0
        for t in 12...14 { peak = max(peak, engine.evaluate(powerW: 35, settings: s, now: Double(t)) ?? 0) }
        XCTAssertGreaterThan(peak, 30)
        var at60: Double?
        var last: Double?
        for t in 15...120 {
            last = engine.evaluate(powerW: 35, settings: s, now: Double(t))
            if t == 70 { at60 = last }                      // 60 s after the step
        }
        XCTAssertLessThan(at60 ?? 0, 5)
        XCTAssertNil(last, "faded once the slow average caught up")
    }

    func testDeadbandAndCap() {
        var (small, smallOut) = stepped(to: 7)               // inside the 3 W deadband
        XCTAssertNil(smallOut)
        XCTAssertNil(small.evaluate(powerW: 7, settings: s, now: 12))
        var capped = s
        capped.maxPercent = 40
        var (big, out) = stepped(to: 200, settings: capped)
        XCTAssertEqual(out ?? 0, 40, accuracy: 1e-9)
        XCTAssertEqual(big.evaluate(powerW: 200, settings: capped, now: 12) ?? 0, 40, accuracy: 1e-9)
    }

    func testDisabledOrBadPowerResets() {
        var (engine, _) = stepped(to: 35)
        XCTAssertNil(engine.evaluate(powerW: nil, settings: s, now: 12))
        XCTAssertNil(engine.fastW)
        XCTAssertNil(engine.evaluate(powerW: 35, settings: s, now: 13), "re-seeded")
        XCTAssertNil(engine.evaluate(powerW: -1, settings: s, now: 14))
        XCTAssertNil(engine.fastW)
        XCTAssertNil(engine.evaluate(powerW: 35, settings: s, now: 15))
        XCTAssertNil(engine.evaluate(powerW: .infinity, settings: s, now: 16))
        XCTAssertNil(engine.evaluate(powerW: 35, settings: s, now: 17))
        var off = s
        off.enabled = false
        XCTAssertNil(engine.evaluate(powerW: 35, settings: off, now: 18))
        XCTAssertNil(engine.fastW)
    }

    func testNonPositiveStepDoesNotAdvance() {
        var (engine, first) = stepped(to: 35)
        let fast = engine.fastW, slow = engine.slowW
        XCTAssertEqual(engine.evaluate(powerW: 80, settings: s, now: 11), first)
        XCTAssertEqual(engine.evaluate(powerW: 80, settings: s, now: 5), first)
        XCTAssertEqual(engine.fastW, fast)
        XCTAssertEqual(engine.slowW, slow)
    }
}
