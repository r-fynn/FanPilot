import FanPilotKit
import Foundation
import XCTest
@testable import FanPilotHelperCore

/// The helper guard (docs/SPEC.md 4.5 #14): a client-held fan whose client vanished while the
/// machine is warm stays at maximum instead of going back to macOS, and ends on cool-down or any
/// explicit release. Mock SMC only.
final class HelperGuardTests: XCTestCase {
    private var logs: LogCapture!

    override func setUp() {
        super.setUp()
        logs = LogCapture()
    }

    override func tearDown() {
        logs = nil
        super.tearDown()
    }

    private let max0: Float = 5349
    private let max1: Float = 5777

    private func harness(_ config: HelperConfig = .guarded(), hot: Double = 45) -> EngineHarness {
        EngineHarness(hot: StubHotSet(hot), config: config)
    }

    /// Connection 1 holds both fans at 3000 RPM at `tempC`, then the machine warms/cools to `tempC`.
    private func holdBoth(_ h: EngineHarness, connection: Int = 1) {
        h.connect(connection)
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: nil), from: connection).reply.ok)
        XCTAssertTrue(h.send(.set(fan: 1, rpm: 3000, ttl: nil), from: connection).reply.ok)
    }

    private func assertGuarded(_ h: EngineHarness, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.smc.byte("F0md"), 1, file: file, line: line)
        XCTAssertEqual(h.smc.byte("F1md"), 1, file: file, line: line)
        XCTAssertEqual(h.smc.float("F0Tg"), max0, file: file, line: line)
        XCTAssertEqual(h.smc.float("F1Tg"), max1, file: file, line: line)
        XCTAssertEqual(h.engine.holdList.map(\.guardHold), [true, true], file: file, line: line)
        XCTAssertEqual(h.engine.holdList.map(\.owner), [nil, nil], file: file, line: line)
    }

    private func assertReleased(_ h: EngineHarness, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(h.smc.byte("F0md"), 0, file: file, line: line)
        XCTAssertEqual(h.smc.byte("F1md"), 0, file: file, line: line)
        XCTAssertTrue(h.engine.holdList.isEmpty, file: file, line: line)
        XCTAssertFalse(h.engine.fanWriter.isOwned(0), file: file, line: line)
        XCTAssertFalse(h.engine.fanWriter.isOwned(1), file: file, line: line)
    }

    private func modeWrites(_ h: EngineHarness) -> [[UInt8]] {
        h.smc.writes(to: "F0md") + h.smc.writes(to: "F1md")
    }

    // MARK: 1-5 conversion on disconnect and lease expiry

    func test01DisconnectAtEightyKeepsBothFansAtMaximum() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.smc.clearWrites()

        h.engine.connectionClosed(1)

        assertGuarded(h)
        XCTAssertTrue(modeWrites(h).isEmpty, "guard only retargets: no mode write, no takeover")
        let status = h.send(.status, from: h.connect(2)).reply.statusReply
        XCTAssertEqual(status?.fans.map(\.guardHold), [true, true])
        XCTAssertEqual(status?.fans.map(\.owned), [true, true])
        XCTAssertEqual(status?.fans.map(\.leaseRemainS), [0, 0])
        XCTAssertTrue(logs.contains(.warning, "guard holds it at maximum"))
    }

    func test02DisconnectAtFortyFiveReleasesAsToday() {
        let h = harness()
        holdBoth(h)
        h.engine.connectionClosed(1)
        assertReleased(h)
        XCTAssertFalse(logs.contains(.warning, "guard holds"))
    }

    func test03LeaseExpiryAtEightyGuardsAtFortyFiveReleases() {
        let hot = harness()
        hot.connect()
        hot.send(.set(fan: 0, rpm: 3000, ttl: 5))
        hot.hot.set(80)
        hot.run(6)
        XCTAssertEqual(hot.engine.holdList.map(\.guardHold), [true])
        XCTAssertEqual(hot.smc.float("F0Tg"), max0)
        XCTAssertEqual(hot.smc.byte("F0md"), 1)

        let cool = harness()
        cool.connect()
        cool.send(.set(fan: 0, rpm: 3000, ttl: 5))
        cool.run(6)
        XCTAssertTrue(cool.engine.holdList.isEmpty)
        XCTAssertEqual(cool.smc.byte("F0md"), 0)
        XCTAssertTrue(logs.contains(.warning, "lease expired"))
    }

    func test04ByeReleasesAndAutoFromAnotherConnectionReleasesAGuardHold() {
        let bye = harness()
        holdBoth(bye)
        bye.hot.set(80)
        bye.tick(1)
        XCTAssertTrue(bye.send(.bye).reply.ok)
        assertReleased(bye)

        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        assertGuarded(h)
        h.connect(2)
        let reply = h.send(.auto(.all), from: 2).reply
        XCTAssertTrue(reply.ok)
        assertReleased(h)
        h.run(5)
        assertReleased(h)
    }

    func test05GuardDisabledReleasesAtEighty() {
        let h = harness(HelperConfig(allowedUIDs: [501], failsafeTempC: 95, leaseMaxSeconds: 30, guardEnabled: false))
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        assertReleased(h)
    }

    // MARK: 6 blind

    func test06UnreadableHotSetReleasesAndBlindGuardHoldIsReleased() {
        let h = harness()
        holdBoth(h)
        h.hot.set(nil)
        h.clock.advance(2)
        h.engine.connectionClosed(1)
        assertReleased(h)

        let b = harness()
        holdBoth(b)
        b.hot.set(80)
        b.tick(1)
        b.engine.connectionClosed(1)
        assertGuarded(b)
        b.hot.set(nil)
        b.run(Int(FailsafeMonitor.blindSeconds) + 2)
        assertReleased(b)
    }

    // MARK: 7-8 cool-down and time limit

    func test07CoolingNeedsOneHundredTwentySecondsAndAWarmSampleRestartsIt() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)

        h.hot.set(55)
        h.run(119)
        assertGuarded(h)          // 118 s since the first cool sample
        h.tick(1)
        assertGuarded(h)          // 119 s
        h.tick(1)
        assertReleased(h)         // 120 s
        XCTAssertTrue(logs.contains(.info, "guard: cooled") || logs.contains(.warning, "guard: cooled")
                      || logs.lines.contains { $0.1.contains("guard: cooled") })

        let r = harness()
        holdBoth(r)
        r.hot.set(80)
        r.tick(1)
        r.engine.connectionClosed(1)
        r.hot.set(55)
        r.run(100)
        r.hot.set(65)
        r.tick(1)                 // warm again: the count restarts
        r.hot.set(55)
        r.run(119)
        assertGuarded(r)
        r.run(2)
        assertReleased(r)
    }

    func test08TimeLimitReleases() {
        let h = harness(.guarded(maxSeconds: 60))
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        h.run(59)
        assertGuarded(h)
        h.run(2)
        assertReleased(h)
    }

    // MARK: 9 no clients

    func test09NoConnectionsGuardHoldKeepsTheOneSecondTickAndSamples() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        XCTAssertEqual(h.engine.connectionCount, 0)
        XCTAssertEqual(h.engine.desiredTickInterval, 1)

        let before = h.hot.readCount
        h.run(5)
        XCTAssertEqual(h.hot.readCount - before, 5, "the hot set is read every tick while a guard hold exists")
        assertGuarded(h)
    }

    // MARK: 10-11 takeover by a new client, heartbeat

    func test10NewConnectionSetTakesOverFromTheGuard() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        h.connect(2)

        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: nil), from: 2).reply.ok)
        let hold = h.engine.holdList.first { $0.fan == 0 }
        XCTAssertEqual(hold?.owner, 2)
        XCTAssertEqual(hold?.guardHold, false)
        XCTAssertEqual(h.engine.holdList.first { $0.fan == 1 }?.guardHold, true)
        XCTAssertTrue(logs.contains(.info, "takes over from the guard"))

        h.hot.set(45)
        h.tick(1)
        h.engine.connectionClosed(2)
        XCTAssertEqual(h.smc.byte("F0md"), 0, "a later disconnect at 45 C releases normally")
        XCTAssertFalse(h.engine.fanWriter.isOwned(0))
    }

    func test11HeartbeatAfterLeaseExpiryIntoGuardHoldReportsNothingOwned() {
        let h = harness()
        h.connect()
        h.send(.set(fan: 0, rpm: 3000, ttl: 5))
        h.hot.set(80)
        h.run(6)
        XCTAssertEqual(h.engine.holdList.map(\.guardHold), [true])
        guard case .heartbeat(let owned) = h.send(.heartbeat(ttl: nil)).reply.body else {
            return XCTFail("no heartbeat reply")
        }
        XCTAssertEqual(owned, [])
    }

    // MARK: 12-14 failsafe

    func test12FailsafeDuringGuardHoldThenCoolDown() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        h.connect(2)
        h.smc.clearWrites()

        h.overheat(96)
        XCTAssertTrue(h.engine.failsafeStatus.active)
        assertGuarded(h)

        h.hot.set(80)
        h.run(20)
        XCTAssertFalse(h.engine.failsafeStatus.active)
        assertGuarded(h)

        h.hot.set(55)
        h.run(119)
        assertGuarded(h)
        h.run(3)
        assertReleased(h)
        XCTAssertTrue(modeWrites(h).filter { $0 == [1] }.isEmpty, "no mode write to manual in any guard path")
    }

    func test13IdleClientFailsafeHoldsBecomeGuardHoldsWhenGuardEnabled() {
        for enabled in [true, false] {
            let config = HelperConfig(allowedUIDs: [501], failsafeTempC: 95, leaseMaxSeconds: 30, guardEnabled: enabled)
            let h = harness(config)
            h.connect()
            h.overheat(96)
            XCTAssertTrue(h.engine.failsafeStatus.active)
            XCTAssertEqual(h.engine.holdList.count, 2)
            h.smc.clearWrites()

            h.hot.set(80)
            h.run(20)
            XCTAssertFalse(h.engine.failsafeStatus.active)
            if enabled {
                assertGuarded(h)
                XCTAssertTrue(modeWrites(h).isEmpty, "converting failsafe holds writes no mode")
            } else {
                assertReleased(h)
            }
        }
    }

    func test14DisconnectDuringFailsafeThenClearAtEightyIsAGuardHold() {
        let h = harness()
        holdBoth(h)
        h.overheat(96)
        h.engine.connectionClosed(1)
        XCTAssertEqual(h.engine.holdList.map(\.owner), [nil, nil])
        XCTAssertEqual(h.engine.holdList.map(\.guardHold), [true, true])

        h.hot.set(80)
        h.run(20)
        XCTAssertFalse(h.engine.failsafeStatus.active)
        assertGuarded(h)
    }

    // MARK: 15-16 sleep, shutdown

    func test15SleepReleasesGuardHoldsAndWakeRestoresNothing() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        assertGuarded(h)

        h.engine.systemWillSleep()
        assertReleased(h)
        h.engine.systemDidWake()
        h.run(10)
        assertReleased(h)
    }

    func test16ShutdownReleasesGuardHolds() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        h.engine.shutdown(reason: "test")
        assertReleased(h)
    }

    // MARK: 17 mode 3

    func test17GuardHeldFanThatMacOSStopsIsHandedBackAndNotRetaken() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        assertGuarded(h)

        h.smc.setUInt8("F0md", 3, attributes: 0xd0)
        h.smc.clearWrites()
        h.tick(1)

        XCTAssertEqual(h.engine.holdList.map(\.fan), [1], "fan 0 was handed back to macOS")
        XCTAssertFalse(h.engine.fanWriter.isOwned(0))
        XCTAssertFalse(h.smc.writes(to: "F0md").contains([1]))
        h.connect(2)
        XCTAssertEqual(h.send(.set(fan: 0, rpm: 3000, ttl: nil), from: 2).reply.err, .modeRejected, "cooldown set")

        h.smc.clearWrites()
        h.run(10)
        XCTAssertFalse(h.engine.fanWriter.isOwned(0))
        XCTAssertFalse(h.smc.writes(to: "F0md").contains([1]), "the guard never retakes the fan")
    }

    func testDisconnectWhileMacOSHasIdleStoppedTheFanNeverWritesManual() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.smc.setUInt8("F0md", 3, attributes: 0xd0)
        h.smc.clearWrites()

        h.engine.connectionClosed(1)

        XCTAssertFalse(h.smc.writes(to: "F0md").contains([1]), "no manual write over a mode-3 fan")
        XCTAssertEqual(h.engine.holdList.map(\.fan), [1], "only the fan still in manual mode is guarded")
        XCTAssertEqual(h.smc.float("F1Tg"), max1)
    }

    // MARK: 18-19 write failure, pending release

    func test18GuardWriteFailureReleasesTheFanAndRecordsTheError() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.smc.behavior = { key, _, _ in key == "F0Tg" ? .fail(0x82) : .apply }

        h.engine.connectionClosed(1)

        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertFalse(h.engine.fanWriter.isOwned(0))
        XCTAssertEqual(h.engine.holdList.map(\.fan), [1])
        XCTAssertEqual(h.smc.float("F1Tg"), max1)
        XCTAssertTrue(h.engine.lastError?.contains("guard could not hold") == true, h.engine.lastError ?? "nil")
    }

    func test19FanWithPendingReleaseIsNotConverted() {
        let h = harness()
        h.connect(1)
        h.connect(2)
        h.send(.set(fan: 0, rpm: 3000, ttl: nil), from: 1)
        h.send(.set(fan: 1, rpm: 3000, ttl: nil), from: 2)
        h.smc.behavior = { key, bytes, _ in key == "F0md" && bytes == [0] ? .ignore : .apply }
        _ = h.send(.auto(.fan(0)), from: 2)           // the release of fan 0 sticks: pending
        XCTAssertEqual(h.engine.fanWriter.ownership(of: 0)?.releasePending, true)

        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        h.engine.connectionClosed(2)

        XCTAssertEqual(h.engine.holdList.map(\.fan), [1], "only fan 1 becomes a guard hold")
        XCTAssertEqual(h.engine.fanWriter.ownership(of: 0)?.releasePending, true)
        let status = h.send(.status, from: h.connect(3)).reply.statusReply
        XCTAssertNil(status?.fans[0].guardHold)
        XCTAssertEqual(status?.fans[1].guardHold, true)
    }

    // MARK: extras

    func testGuardNeverTouchesAFanThatWasNotOwned() {
        let h = harness()
        h.connect()
        h.send(.set(fan: 0, rpm: 3000, ttl: nil))
        h.hot.set(80)
        h.tick(1)
        h.smc.clearWrites()

        h.engine.connectionClosed(1)
        h.run(10)

        XCTAssertEqual(h.engine.holdList.map(\.fan), [0])
        XCTAssertTrue(h.smc.writes(to: "F1md").isEmpty)
        XCTAssertTrue(h.smc.writes(to: "F1Tg").isEmpty)
        XCTAssertTrue(h.smc.writes(to: "F0md").isEmpty)
    }

    func testAutoDuringFailsafeOnAGuardHoldClearsTheMarkUntilTheFailsafeClears() {
        let h = harness()
        holdBoth(h)
        h.hot.set(80)
        h.tick(1)
        h.engine.connectionClosed(1)
        h.connect(2)
        h.overheat(96)

        _ = h.send(.auto(.all), from: 2)
        XCTAssertEqual(h.engine.holdList.map(\.guardHold), [false, false], "failsafe-only while hot")
        XCTAssertEqual(h.smc.byte("F0md"), 1)

        h.hot.set(80)
        h.run(20)
        assertGuarded(h)     // D8: becomes a guard hold again; a second auto releases it
        _ = h.send(.auto(.all), from: 2)
        assertReleased(h)
    }

    func testBelowGuardThresholdAtDisconnectReleasesEvenWhenWarmish() {
        let h = harness(.guarded(holdAboveC: 75))
        holdBoth(h)
        h.hot.set(72)
        h.tick(1)
        h.engine.connectionClosed(1)
        assertReleased(h)
    }
}

/// Parked guard holds: a client that vanishes while the Mac is cool and on its adapter leaves its
/// fans at minimum instead of handing them into macOS's idle stop.
final class HelperParkTests: XCTestCase {
    private let min0: Float = 1200
    private let max0: Float = 5349

    private func parkedHarness(hot: Double = 45) -> EngineHarness {
        let h = EngineHarness(hot: StubHotSet(hot), config: .guarded())
        h.onAC = true
        h.connect(1)
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: nil), from: 1).reply.ok)
        XCTAssertTrue(h.send(.set(fan: 1, rpm: 3000, ttl: nil), from: 1).reply.ok)
        return h
    }

    func testCoolDisconnectOnAdapterParksAtMinimum() {
        let h = parkedHarness()
        h.engine.connectionClosed(1)
        XCTAssertEqual(h.smc.byte("F0md"), 1, "still manual: macOS cannot idle-stop it")
        XCTAssertEqual(h.smc.float("F0Tg"), Float(h.engine.fanWriter.topology.fan(0)?.minRPM ?? 0))
        XCTAssertEqual(h.engine.holdList.map(\.guardHold), [true, true])
        h.run(600)
        XCTAssertEqual(h.smc.byte("F0md"), 1, "a parked fan is not released when cool")
        XCTAssertEqual(h.engine.holdList.count, 2)
    }

    func testCoolDisconnectOnBatteryStillReleases() {
        let h = parkedHarness()
        h.onAC = false
        h.engine.connectionClosed(1)
        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty)
    }

    func testAParkedFanEscalatesToMaximumWhenHotAndParksAgainOnceCool() {
        let h = parkedHarness()
        h.engine.connectionClosed(1)
        h.hot.set(80)
        h.run(3)
        XCTAssertEqual(h.smc.float("F0Tg"), max0, "hot: raised to maximum")
        h.hot.set(50)
        h.run(200)
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertEqual(h.smc.float("F0Tg"), Float(h.engine.fanWriter.topology.fan(0)?.minRPM ?? 0), "cool on adapter: parked again, not released")
    }

    func testAParkedFanIsReleasedAfterAMinuteOnBattery() {
        let h = parkedHarness()
        h.engine.connectionClosed(1)
        h.onAC = false
        h.run(Int(HelperEngine.parkedBatteryGraceSeconds) - 5)
        XCTAssertEqual(h.smc.byte("F0md"), 1, "a brief unplug keeps the parking")
        h.run(10)
        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty)
    }

    /// 2026-11-28 01:19-01:29: several few-second drops of the charger connection.
    func testAFlappingAdapterKeepsTheParking() {
        let h = parkedHarness()
        h.engine.connectionClosed(1)
        for _ in 0..<5 {
            h.onAC = false
            h.run(10)
            h.onAC = true
            h.run(30)
        }
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertEqual(h.smc.byte("F1md"), 1)
        XCTAssertEqual(h.engine.holdList.count, 2)
    }

    func testStatusMarksParkedFans() {
        let h = parkedHarness()
        XCTAssertEqual(h.send(.status).reply.statusReply?.fans.map(\.parked), [nil, nil])
        h.engine.connectionClosed(1)
        h.connect(2)
        let fans = h.send(.status, from: 2).reply.statusReply?.fans
        XCTAssertEqual(fans?.map(\.parked), [true, true])
        XCTAssertEqual(fans?.map(\.guardHold), [true, true])
    }

    // MARK: Sleep on the adapter

    /// 2026-11-29: every sleep released the fans; macOS idle-stopped them and they were still in mode 3
    /// after wake, where FanPilot may not take them, so no hold came back until a load made macOS spin them.
    func testSleepOnTheAdapterParksHeldFansAndWakeKeepsThem() {
        let h = parkedHarness()
        h.engine.systemWillSleep()
        XCTAssertEqual(h.smc.byte("F0md"), 1, "parked, not released into idle stop")
        XCTAssertEqual(h.smc.byte("F1md"), 1)
        XCTAssertEqual(h.smc.float("F0Tg"), Float(h.engine.fanWriter.topology.fan(0)?.minRPM ?? 0))
        XCTAssertEqual(h.send(.heartbeat(ttl: nil)).reply.heartbeatOwned, [], "the helper holds them now, not the client")

        h.engine.systemDidWake()
        XCTAssertEqual(h.smc.byte("F0md"), 1, "wake leaves a parked fan in manual mode")
        h.run(10)
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertEqual(h.engine.holdList.count, 2)

        // The app's fresh controller takes them over again.
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 2500, ttl: nil)).reply.ok)
        XCTAssertEqual(h.smc.float("F0Tg"), 2500)
        XCTAssertEqual(h.send(.heartbeat(ttl: nil)).reply.heartbeatOwned, [0])
    }

    func testSleepOnBatteryStillReleases() {
        let h = parkedHarness()
        h.onAC = false
        h.engine.systemWillSleep()
        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertEqual(h.smc.byte("F1md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty)
    }

    func testSleepWithTheGuardDisabledStillReleases() {
        let h = EngineHarness(hot: StubHotSet(45), config: .unguarded)
        h.onAC = true
        h.connect(1)
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: nil)).reply.ok)
        h.engine.systemWillSleep()
        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty)
    }

    /// The app asks for `auto` before sleeping when it does not hold the fans on the adapter. Whichever
    /// of its request and the helper's own sleep notice comes first, the fans end up released.
    func testAClientAutoAfterTheSleepParkingStillReleases() {
        let h = parkedHarness()
        h.engine.systemWillSleep()
        XCTAssertTrue(h.send(.auto(.all)).reply.ok)
        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty)
    }

    /// If the firmware idle-stopped a parked fan during the sleep, wake lets it go without any write
    /// of the mode byte (no manual-mode write over mode 3, and none at all while the SMC settles).
    func testWakeLetsGoOfAParkedFanTheFirmwareIdleStopped() {
        let h = parkedHarness()
        h.engine.systemWillSleep()
        h.smc.setUInt8("F0md", 3, attributes: 0xD0)
        let before = h.smc.writes.count
        h.engine.systemDidWake()
        XCTAssertFalse(h.smc.writes.dropFirst(before).contains { $0.key == "F0md" }, "nothing written over mode 3")
        XCTAssertEqual(h.smc.byte("F0md"), 3)
        XCTAssertFalse(h.engine.fanWriter.isOwned(0))
        XCTAssertEqual(h.engine.holdList.map(\.fan), [1], "the other fan stays parked")
        XCTAssertEqual(h.smc.byte("F1md"), 1)
        h.run(10)
        XCTAssertEqual(h.smc.byte("F0md"), 3)
    }

    func testExplicitAutoAndANewClientBothEndTheParking() {
        let h = parkedHarness()
        h.engine.connectionClosed(1)
        h.connect(2)
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 4000, ttl: nil), from: 2).reply.ok)
        XCTAssertEqual(h.smc.float("F0Tg"), 4000, "a new client takes over at once")
        XCTAssertTrue(h.send(.auto(.all), from: 2).reply.ok)
        XCTAssertEqual(h.smc.byte("F0md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty, "auto releases everything, parked or not")
    }

    func testParkingEndsAtTheGuardTimeLimit() {
        let h = EngineHarness(hot: StubHotSet(45), config: .guarded(maxSeconds: 60))
        h.onAC = true
        h.connect(1)
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: nil), from: 1).reply.ok)
        h.engine.connectionClosed(1)
        h.run(61)
        XCTAssertEqual(h.smc.byte("F0md"), 0)
    }
}
