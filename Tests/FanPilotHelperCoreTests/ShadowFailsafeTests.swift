import FanPilotKit
import XCTest
@testable import FanPilotHelperCore

final class ShadowFailsafeTests: XCTestCase {
    private func samples(_ time: Double, ordinary: Double? = 80.1, raw: Double? = 110) -> [ShadowSample] {
        var result: [ShadowSample] = []
        if let ordinary { result.append(ShadowSample(key: "TVD0", value: ordinary, sampledAt: time)) }
        if let raw { result.append(ShadowSample(key: "TCMz", value: raw, sampledAt: time)) }
        return result
    }

    func testShortRawSpikesNeverEnter() {
        for raw in [112.0, 114, 117] {
            var m = ShadowFailsafe(triggerC: 100)
            for t in [0.0, 1, 2, 2.99] {
                XCTAssertNil(m.update(now: t, samples: samples(t, raw: raw), controlling: true))
            }
            XCTAssertNil(m.update(now: 3, samples: samples(3, raw: 111), controlling: true))
            XCTAssertFalse(m.active)
        }
    }

    func testDwellEntersOnFirstObservationAtThreeSeconds() {
        var m = ShadowFailsafe(triggerC: 100)
        for t in [0.0, 1, 2, 2.99] {
            XCTAssertNil(m.update(now: t, samples: samples(t, raw: 112), controlling: true))
        }
        XCTAssertEqual(m.update(now: 3, samples: samples(3, raw: 112), controlling: true), "entry")
        XCTAssertEqual(m.branch, "raw-dwell")
        XCTAssertEqual(m.since, 3)
    }

    func testImmediateAndLowerConfiguredTrigger() {
        for trigger in [85.0, 95, 100] {
            var m = ShadowFailsafe(triggerC: trigger)
            XCTAssertEqual(m.update(now: 0, samples: samples(0, ordinary: 70.1, raw: trigger + 18), controlling: false), "entry")
            XCTAssertEqual(m.branch, "raw-immediate")
        }
    }

    func testGapsStaleDuplicatesAndParkedCannotAdvanceDwell() {
        var m = ShadowFailsafe(triggerC: 100)
        _ = m.update(now: 0, samples: samples(0, raw: 112), controlling: true)
        _ = m.update(now: 1, samples: samples(0, raw: 112), controlling: true)
        XCTAssertEqual(m.dwell, 0)
        _ = m.update(now: 2, samples: samples(2, raw: 112), controlling: true)
        _ = m.update(now: 4, samples: samples(4, raw: 112), controlling: true)
        XCTAssertEqual(m.dwell, 0)
        _ = m.update(now: 5, samples: samples(5, raw: nil) + [ShadowSample(key: "Tp29", value: 40, sampledAt: 5)], controlling: true)
        XCTAssertNil(m.raw)
        for t in [6.0, 7, 8] { _ = m.update(now: t, samples: samples(t, raw: 112), controlling: true) }
        XCTAssertFalse(m.active)
        XCTAssertEqual(m.update(now: 9, samples: samples(9, raw: 112), controlling: true), "entry")
    }

    func testClearRequiresTenSecondsOfBothFreshCoolBranches() {
        var m = ShadowFailsafe(triggerC: 100)
        _ = m.update(now: 0, samples: samples(0, raw: 118), controlling: true)
        for t in 1...9 { _ = m.update(now: Double(t), samples: samples(Double(t), raw: 104), controlling: true) }
        _ = m.update(now: 10, samples: samples(10, raw: nil), controlling: true)
        XCTAssertTrue(m.active)
        for t in 11...20 { XCTAssertNil(m.update(now: Double(t), samples: samples(Double(t), raw: 104), controlling: true)) }
        XCTAssertEqual(m.update(now: 21, samples: samples(21, raw: 104), controlling: true), "exit")
        XCTAssertFalse(m.active)
    }

    func testGridCollisionTVD0StaysOrdinaryAndProvidersCountOnce() {
        var m = ShadowFailsafe(triggerC: 100)
        let first = samples(0, ordinary: 100, raw: nil)
        XCTAssertNil(m.update(now: 0, samples: first + first, controlling: true))
        XCTAssertNil(m.update(now: 0, samples: first, controlling: true))
        XCTAssertFalse(m.active)
        XCTAssertEqual(m.update(now: 1, samples: samples(1, ordinary: 100, raw: nil), controlling: true), "entry")
        XCTAssertEqual(m.branch, "ordinary")
        XCTAssertNil(m.raw)
    }

    func testReferenceLossUsesConservativeRawConfirmationThenBlindExit() {
        var m = ShadowFailsafe(triggerC: 100)
        _ = m.update(now: 0, samples: samples(0, raw: 106), controlling: true)
        for t in 1...10 { _ = m.update(now: Double(t), samples: samples(Double(t), ordinary: nil, raw: 106), controlling: true) }
        XCTAssertFalse(m.active)
        XCTAssertNil(m.update(now: 11, samples: samples(11, ordinary: nil, raw: 106), controlling: true))
        XCTAssertEqual(m.update(now: 12, samples: samples(12, ordinary: nil, raw: 106), controlling: true), "entry")
        for t in 13...22 { _ = m.update(now: Double(t), samples: [], controlling: true) }
        XCTAssertEqual(m.update(now: 23, samples: [], controlling: true), "exit-blind")
    }

    func testLegacyTripsCoveredAtSameOrEarlierObservation() {
        for trigger in [85.0, 95, 100] {
            for trace in [[80.1, trigger, trigger, 80.1], [80.1, trigger + 5, trigger + 5, 80.1]] {
                var legacy = FailsafeMonitor(triggerC: trigger)
                var shadow = ShadowFailsafe(triggerC: trigger)
                for (i, ordinary) in trace.enumerated() {
                    let t = Double(i)
                    _ = shadow.update(now: t, samples: samples(t, ordinary: ordinary, raw: 110), controlling: true)
                    if case .enteredHot = legacy.update(now: t, hotMax: ordinary, controlling: true) {
                        XCTAssertTrue(shadow.active)
                    }
                }
            }
        }
    }

    func testShadowEnabledPreservesLegacyTransitionsPollingAndFanWrites() {
        let baseline = EngineHarness()
        let observed = EngineHarness(model: "Mac16,8")
        baseline.connect(); observed.connect()
        var sawLegacyHot = false
        var sawRawShadowOnly = false
        for temp in [80.0, 101, 101, 80, 80, 80, 80, 80, 80, 80, 80, 80, 80, 80] {
            baseline.hot.set(temp); observed.hot.set(temp)
            let time = observed.clock.now + 5
            observed.hot.shadowSamples = samples(time, ordinary: temp, raw: 118)
            baseline.tick(5); observed.tick(5)
            sawLegacyHot = sawLegacyHot || observed.engine.failsafeStatus.active
            let status = observed.send(.status).reply.statusReply
            sawRawShadowOnly = sawRawShadowOnly || (status?.shadow?.active == true && !observed.engine.failsafeStatus.active)
            XCTAssertEqual(baseline.engine.failsafeStatus, observed.engine.failsafeStatus)
            XCTAssertEqual(baseline.engine.desiredTickInterval, observed.engine.desiredTickInterval)
            XCTAssertEqual(baseline.smc.writes, observed.smc.writes)
        }
        XCTAssertTrue(sawLegacyHot)
        XCTAssertTrue(sawRawShadowOnly)
        XCTAssertFalse(observed.engine.failsafeStatus.active, "legacy clearance is unchanged while shadow stays hot")
    }

    func testStartupAndIndependentProviderReferenceLossCoverLegacyRawFallback() {
        // An on-grid filtered identity remains ordinary but does not enable the legacy offset.
        var startup = ShadowFailsafe(triggerC: 100)
        XCTAssertNil(startup.update(now: 0, samples: samples(0, ordinary: 90, raw: 110), controlling: true))
        XCTAssertEqual(startup.update(now: 1, samples: samples(1, ordinary: 90, raw: 110), controlling: true), "entry")
        XCTAssertEqual(startup.winner?.key, "TCMz")
        // One provider has a reference, the other does not. The latter's unadjusted trip still counts.
        var independent = ShadowFailsafe(triggerC: 100)
        for t in [0.0, 1] {
            var inputs = samples(t, ordinary: 80.1, raw: 110)
            inputs.append(ShadowSample(key: "TCMz", value: 110, sampledAt: t, conservativeRaw: true))
            _ = independent.update(now: t, samples: inputs, controlling: true)
        }
        XCTAssertTrue(independent.active)
        XCTAssertEqual(independent.winner?.key, "TCMz")
    }

    func testClearGapsStaleParkedAndHysteresisResetTimer() {
        var m = ShadowFailsafe(triggerC: 100)
        _ = m.update(now: 0, samples: samples(0, raw: 118), controlling: true)
        for t in 1...9 { _ = m.update(now: Double(t), samples: samples(Double(t), raw: 104), controlling: true) }
        _ = m.update(now: 12, samples: samples(12, raw: 104), controlling: true)
        XCTAssertTrue(m.active)
        _ = m.update(now: 13, samples: samples(12, raw: 104), controlling: true)
        _ = m.update(now: 14, samples: samples(14, raw: nil) + [ShadowSample(key: "Tp29", value: 40, sampledAt: 14)], controlling: true)
        _ = m.update(now: 15, samples: samples(15, ordinary: 93, raw: 104), controlling: true)
        _ = m.update(now: 16, samples: samples(16, raw: 105), controlling: true)
        for t in 17...26 { XCTAssertNil(m.update(now: Double(t), samples: samples(Double(t), raw: 104), controlling: true)) }
        XCTAssertEqual(m.update(now: 27, samples: samples(27, raw: 104), controlling: true), "exit")
    }

    func testMixedKeyAndTypedClassification() {
        var m = ShadowFailsafe(triggerC: 100)
        _ = m.update(now: 0, samples: samples(0, raw: 110.1), controlling: false)
        _ = m.update(now: 1, samples: samples(1, raw: 112), controlling: false)
        XCTAssertEqual(m.raw?.key, "TCMz")
        XCTAssertEqual(m.ordinary?.key, "TVD0")
        var intel = ShadowFailsafe(triggerC: 100)
        _ = intel.update(now: 0, samples: [ShadowSample(key: "Tp29", value: 118, isFloat: false, sampledAt: 0)], controlling: false)
        XCTAssertNil(intel.raw)
        XCTAssertFalse(intel.active)
    }

    func testInfoTransitionsAreMachineReadableAndSleepLogsExits() throws {
        let log = LogCapture()
        let h = EngineHarness(model: "Mac16,8")
        h.connect()
        h.hot.set(101)
        h.hot.shadowSamples = samples(h.clock.now + 5, ordinary: 101.1, raw: 118)
        h.tick(5)
        h.hot.shadowSamples = samples(h.clock.now + 1, ordinary: 101.1, raw: 118)
        h.tick(1)
        h.engine.systemWillSleep()
        let events = try log.lines.filter { $0.1.hasPrefix("SHADOW ") }.map { level, line -> [String: Any] in
            XCTAssertEqual(level, .info)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.dropFirst(7).utf8)) as? [String: Any])
        }
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events.filter { $0["event"] as? String == "entry" }.count, 2)
        XCTAssertEqual(events.filter { $0["event"] as? String == "exit-reset" }.count, 2)
        for event in events {
            for field in ["rule", "event", "branch", "key", "value", "ordinaryMax", "rawMax", "dwell", "referenceAge", "sampledAt"] {
                XCTAssertNotNil(event[field])
            }
        }
    }

    func testRawAcquisitionGapDoesNotBorrowObservationTime() {
        var m = ShadowFailsafe(triggerC: 100)
        _ = m.update(now: 0, samples: samples(0, raw: 112), controlling: true)
        _ = m.update(now: 1, samples: samples(0.5, raw: 112), controlling: true)
        _ = m.update(now: 2, samples: samples(2, raw: 112), controlling: true)
        _ = m.update(now: 3, samples: samples(2.5, raw: 112), controlling: true)
        XCTAssertFalse(m.active)
        XCTAssertEqual(m.dwell, 2.5)
        _ = m.update(now: 4, samples: samples(4, raw: 112), controlling: true)
        XCTAssertTrue(m.active)
    }

    func testStatusRoundTripAndOlderReply() throws {
        let status = ShadowStatus(active: true, branch: "raw-dwell", since: 3, rawMax: 112, ordinaryMax: 90, legacyActive: false)
        let reply = WireReply.success(id: 1, body: .status(StatusReply(fans: [], shadow: status)))
        let decoded = try WireCodec.decode(WireReply.self, from: WireCodec.encode(reply))
        XCTAssertEqual(decoded, reply)
        let old = try WireCodec.decode(WireReply.self, from: Data("{\"id\":1,\"ok\":true,\"op\":\"status\",\"fans\":[]}".utf8))
        if case .status(let oldStatus) = old.body { XCTAssertNil(oldStatus.shadow) } else { XCTFail() }
    }
}
