import FanPilotKit
import XCTest
@testable import FanPilotHelperCore

/// The 2026-11-27 incident on an M4 Pro (fans 2317...7826 RPM, `Ftst` present): after a dropped
/// connection a re-take raced macOS's idle stop, a mode write the SMC refused landed late, and fan 1
/// sat in manual mode at target 0 and 0 RPM for 42 minutes with its release refused (0x82) and
/// `FBAD` latched, while the failsafe forced only fan 0 to maximum. These tests pin the safety nets
/// added for it: the watchdog sweep, the post-failure re-check, the release back-off, the failsafe
/// for stuck fans, the deferred `Ftst` reset and the status fields.
final class FanWatchdogTests: XCTestCase {
    private var logs: LogCapture!

    override func setUp() {
        super.setUp()
        logs = LogCapture()
    }

    override func tearDown() {
        logs = nil
        super.tearDown()
    }

    /// Mock fan 1: 1350...5777 RPM; fan 0: 1350...5349 RPM.
    private static func floor(min: Double, max: Double) -> Double {
        (min + FanWriter.stuckReleaseFraction * (max - min)).rounded()
    }
    private let floor0 = FanWatchdogTests.floor(min: 1350, max: 5349)
    private let floor1 = FanWatchdogTests.floor(min: 1350, max: 5777)

    private func makeWriter(_ smc: MockSMC, clock: FakeClock,
                            sleep: @escaping (TimeInterval) -> Void = { _ in }) -> FanWriter {
        FanWriter(smc: smc, topology: FanTopology.discover(smc: smc), sleep: sleep, clock: { clock.now })
    }

    private func target(_ smc: MockSMC, _ fan: Int) -> Double {
        Double(smc.float(MockSMC.key(fan, "Tg")) ?? -1)
    }

    /// Positions of writes in the global write log.
    private func firstIndex(_ smc: MockSMC, _ key: FourCC, where match: ([UInt8]) -> Bool = { _ in true }) -> Int? {
        smc.writes.firstIndex { $0.key == key && match($0.bytes) }
    }

    // MARK: P0-3a: a mode write that reports failure but lands

    func testAModeWriteThatReportsFailureButLandsGetsASafeTargetBeforeItIsReleased() {
        let smc = MockSMC.appleSilicon()
        smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [1] ? .fail(0x82) : .apply }
        let clock = FakeClock()
        var landed = false
        let writer = makeWriter(smc, clock: clock, sleep: { seconds in
            // The refused write lands while the writer waits `engageSettle` before looking again.
            if seconds == RetryPolicy.standard.engageSettle, !landed {
                landed = true
                smc.setUInt8("F1md", 1, attributes: 0xD0)
            }
        })

        XCTAssertThrowsError(try writer.takeover(fan: 1, rpm: 3000))

        XCTAssertTrue(landed)
        XCTAssertEqual(smc.byte("F1md"), 0, "returned to auto")
        let safeWrite = firstIndex(smc, "F1Tg") { (SMCCodec.decodeFloat($0) ?? 0) >= Float(self.floor1) }
        let autoWrite = firstIndex(smc, "F1md") { $0 == [0] }
        XCTAssertNotNil(safeWrite, "a safe target was written")
        XCTAssertNotNil(autoWrite)
        XCTAssertLessThan(safeWrite ?? .max, autoWrite ?? .min, "target FIRST, then auto")
        XCTAssertFalse(smc.writes(to: "F1Tg").contains(f(0)), "never a zero target")
        XCTAssertTrue(logs.contains(.critical, "manual mode landed after the takeover gave up"))
        XCTAssertTrue(logs.contains(.warning, "manual mode not accepted after 8 attempts (8 SMC errors"))
        XCTAssertFalse(writer.isOwned(1))
    }

    // MARK: P0-1: the watchdog sweep

    func testSweepSecuresAFanThatFlipsToManualAfterAFailedEngage() {
        let smc = MockSMC.appleSilicon()
        smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [1] ? .ignore : .apply }
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        XCTAssertThrowsError(try writer.takeover(fan: 1, rpm: 3000))
        XCTAssertNil(writer.sweep(now: clock.now, held: [])[1], "nothing to do yet")

        // Seconds later the firmware applies one of the ignored writes: manual, target 0.
        smc.behavior = nil
        smc.setUInt8("F1md", 1, attributes: 0xD0)
        smc.setFloat("F1Tg", 0, attributes: 0xD4)
        smc.clearWrites()
        clock.advance(3)

        XCTAssertEqual(writer.sweep(now: clock.now, held: []), [1: .manualWithoutOwner])

        XCTAssertGreaterThanOrEqual(target(smc, 1), floor1 - 1, "a cooling target, never 0")
        XCTAssertEqual(smc.byte("F1md"), 0, "then back to auto: no client holds it")
        XCTAssertLessThan(firstIndex(smc, "F1Tg") ?? .max, firstIndex(smc, "F1md") ?? .min, "target first")
        XCTAssertTrue(logs.contains(.critical, "fan 1: watchdog: manual without owner [mode 1, target 0"))
        XCTAssertTrue(writer.needsFrequentChecks(now: clock.now))

        // Once back in auto the fault clears and nothing more is written.
        smc.clearWrites()
        XCTAssertTrue(writer.sweep(now: clock.now + 1, held: []).isEmpty)
        XCTAssertNil(writer.fault(of: 1))
        XCTAssertTrue(smc.writes.isEmpty)
        XCTAssertTrue(logs.contains(.info, "manual without owner cleared"))
    }

    func testAnOwnedFanThatReadsStoppedForTenSecondsIsAFault() throws {
        let smc = MockSMC.appleSilicon()
        smc.spinsToTarget = false        // F1Ac stays 0: the fan does not turn
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 1, rpm: 3000)
        smc.clearWrites()

        for second in 0..<Int(FanWriter.watchdogGraceSeconds) {
            XCTAssertTrue(writer.sweep(now: clock.now, held: [1]).isEmpty, "grace, second \(second)")
            clock.advance(1)
        }
        XCTAssertTrue(smc.writes.isEmpty)

        XCTAssertEqual(writer.sweep(now: clock.now, held: [1]), [1: .stoppedWhileHeld])
        XCTAssertEqual(writer.fault(of: 1), .stoppedWhileHeld)
        XCTAssertEqual(target(smc, 1), floor1, "raised to the safety target")
        XCTAssertEqual(writer.ownership(of: 1)?.appliedRPM, floor1, "reassertion must not undo it")
        XCTAssertEqual(smc.byte("F1md"), 1, "a client holds it: not released")
        XCTAssertTrue(logs.contains(.critical, "fan 1: watchdog: stopped while held [mode 1, target 3000, actual 0"))

        // The critical line is once per episode; it clears when the fan turns.
        _ = writer.sweep(now: clock.now + 1, held: [1])
        XCTAssertEqual(logs.lines.filter { $0.0 == .critical && $0.1.contains("stopped while held") }.count, 1)
        smc.setFloat("F1Ac", 4000)
        _ = writer.sweep(now: clock.now + 2, held: [1])
        XCTAssertNil(writer.fault(of: 1))
    }

    func testAnOwnedFanThatStopsWithoutAClientIsSecuredAndReleased() throws {
        let smc = MockSMC.appleSilicon()
        smc.spinsToTarget = false
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 0, rpm: 2000)
        for _ in 0...Int(FanWriter.watchdogGraceSeconds) {
            _ = writer.sweep(now: clock.now, held: [])
            clock.advance(1)
        }
        XCTAssertGreaterThanOrEqual(target(smc, 0), floor0)
        XCTAssertEqual(smc.byte("F0md"), 0)
        XCTAssertFalse(writer.isOwned(0))
    }

    func testSpinUpWithinTheGraceIsNoFault() throws {
        let smc = MockSMC.appleSilicon()
        smc.spinsToTarget = false
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 0, rpm: 2000)
        smc.clearWrites()

        for second in 0..<Int(FanWriter.watchdogGraceSeconds) {
            if second == 6 { smc.setFloat("F0Ac", 1900) }      // spun up from idle stop after 6 s
            XCTAssertTrue(writer.sweep(now: clock.now, held: [0]).isEmpty)
            clock.advance(1)
        }
        for _ in 0..<20 {
            XCTAssertTrue(writer.sweep(now: clock.now, held: [0]).isEmpty)
            clock.advance(1)
        }
        XCTAssertNil(writer.fault(of: 0))
        XCTAssertTrue(smc.writes.isEmpty, "a healthy held fan is only read")
        XCTAssertFalse(logs.contains(.critical, "watchdog"))
    }

    func testATargetBelowTheMinimumIsRaisedButNotWhileTheOSDucksTheFans() throws {
        let smc = MockSMC.appleSilicon()
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 0, rpm: 2000)

        smc.set("DICT", type: "flag", attributes: 0xC0, bytes: [1])
        smc.setFloat("F0Tg", 0, attributes: 0xD4)
        XCTAssertTrue(writer.sweep(now: clock.now, held: [0]).isEmpty, "DICT: the low target is the OS's doing")

        smc.set("DICT", type: "flag", attributes: 0xC0, bytes: [0])
        XCTAssertEqual(writer.sweep(now: clock.now, held: [0]), [0: .targetBelowMinimum])
        XCTAssertEqual(target(smc, 0), floor0)
    }

    func testFBADIsReportedAsAFault() {
        let smc = MockSMC.appleSilicon()
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        smc.set("FBAD", type: .hex, attributes: 0xD0, bytes: [0x02])
        XCTAssertEqual(writer.sweep(now: clock.now, held: []), [1: .fbad])
        XCTAssertEqual(writer.fbadFlag(fan: 1), true)
        XCTAssertEqual(writer.fbadFlag(fan: 0), false)
        XCTAssertTrue(smc.writes.isEmpty, "FBAD alone is reported, not acted on")
        XCTAssertTrue(logs.contains(.critical, "FBAD 0x02"))
    }

    // MARK: P0-3c: live limits while stuck

    /// After wake, discovery distrusts the fan (FBAD latched): its recovery `FanInfo` has 0/0 limits.
    /// The stuck release must still hold a cooling speed from the LIVE limits.
    func testAStuckFanThatDiscoveryDistrustsStillGetsASafeTargetFromLiveLimits() throws {
        let smc = MockSMC.appleSilicon()
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 1, rpm: 3000)
        smc.set("FBAD", type: .hex, attributes: 0xD0, bytes: [0x02])
        writer.updateTopology(FanTopology.discover(smc: smc))
        XCTAssertFalse(writer.topology.fan(1)?.backend.canControl ?? true)
        smc.setFloat("F1Tg", 0, attributes: 0xD4)
        smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [0] ? .fail(0x82) : .apply }

        guard case .pending = writer.release(fan: 1, reason: "test") else { return XCTFail("expected pending") }
        XCTAssertEqual(target(smc, 1), floor1)
    }

    // MARK: P0-4c: back-off of pending release retries

    func testPendingReleaseRetriesBackOff() throws {
        let smc = MockSMC.appleSilicon()
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 1, rpm: 3000)
        smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [0] ? .fail(0x82) : .apply }
        _ = writer.release(fan: 1, reason: "test")
        smc.clearWrites()

        var attempts: [Int] = []
        for second in 1...40 {
            clock.advance(1)
            if !writer.retryPendingReleases(now: clock.now).isEmpty { attempts.append(second) }
        }
        XCTAssertEqual(attempts, [1, 3, 8, 18, 28, 38], "1, 2, 5, 10 s, then every 10 s")
        XCTAssertEqual(smc.writes(to: "F1md").count, attempts.count, "one write per slot")

        // Success is logged with how long it was stuck.
        smc.behavior = nil
        clock.advance(10)
        XCTAssertEqual(writer.retryPendingReleases(now: clock.now), [1: .released])
        XCTAssertTrue(logs.contains(.info, "fan 1: release stuck after 50 s"))
    }

    func testATakeoverOfAPendingFanDoesNotWriteBeforeItsSlot() throws {
        let smc = MockSMC.appleSilicon()
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 1, rpm: 3000)
        smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [0] ? .fail(0x82) : .apply }
        _ = writer.release(fan: 1, reason: "test")
        smc.clearWrites()

        XCTAssertThrowsError(try writer.takeover(fan: 1, rpm: 3000))
        XCTAssertTrue(smc.writes(to: "F1md").isEmpty, "not due yet: refused without a write")
        clock.advance(1)
        XCTAssertThrowsError(try writer.takeover(fan: 1, rpm: 3000))
        XCTAssertEqual(smc.writes(to: "F1md"), [[0]], "one attempt, not five")
    }

    // MARK: Ftst

    func testFtstIsNotToggledWhenAFanIsRetakenWithinTheDelay() throws {
        let smc = MockSMC.appleSilicon()
        smc.setUInt8("Ftst", 0, attributes: 0xD0)
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 0, rpm: 3000)
        writer.release(fan: 0, reason: "test")
        clock.advance(2)
        writer.resetFtstIfDue(now: clock.now)
        try writer.takeover(fan: 1, rpm: 3000)
        clock.advance(10)
        writer.resetFtstIfDue(now: clock.now)
        XCTAssertFalse(smc.writes(to: "Ftst").contains([0]), "no 1/0/1 toggle: \(smc.writes(to: "Ftst"))")
        XCTAssertEqual(smc.byte("Ftst"), 1)
    }

    func testFtstIsNeverResetWhileAReleaseIsPending() throws {
        let smc = MockSMC.appleSilicon()
        smc.setUInt8("Ftst", 0, attributes: 0xD0)
        let clock = FakeClock()
        let writer = makeWriter(smc, clock: clock)
        try writer.takeover(fan: 0, rpm: 3000)
        try writer.takeover(fan: 1, rpm: 3000)
        writer.release(fan: 0, reason: "test")
        smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [0] ? .fail(0x82) : .apply }
        _ = writer.release(fan: 1, reason: "test")

        clock.advance(30)
        writer.resetFtstIfDue(now: clock.now)
        writer.resetFtstIfDue(now: clock.now, force: true)
        XCTAssertEqual(smc.byte("Ftst"), 1, "fan 1 may still need the unlock")

        smc.behavior = nil
        clock.advance(10)
        XCTAssertEqual(writer.retryPendingReleases(now: clock.now), [1: .released])
        writer.resetFtstIfDue(now: clock.now)
        XCTAssertEqual(smc.byte("Ftst"), 1, "the delay starts at the last release")
        clock.advance(FanWriter.ftstResetDelay)
        writer.resetFtstIfDue(now: clock.now)
        XCTAssertEqual(smc.byte("Ftst"), 0)
    }
}

// MARK: - Engine

final class EngineWatchdogTests: XCTestCase {
    private var logs: LogCapture!

    override func setUp() {
        super.setUp()
        logs = LogCapture()
    }

    override func tearDown() {
        logs = nil
        super.tearDown()
    }

    private func longLeases() -> HelperConfig {
        HelperConfig(allowedUIDs: [501], failsafeTempC: 95, leaseMaxSeconds: 3600, guardEnabled: false)
    }

    /// Both fans held, then `auto all` with fan 1's mode key refusing auto (0x82).
    private func pendingFan1(_ h: EngineHarness) {
        h.connect()
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: 600)).reply.ok)
        XCTAssertTrue(h.send(.set(fan: 1, rpm: 3000, ttl: 600)).reply.ok)
        h.smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [0] ? .fail(0x82) : .apply }
        XCTAssertFalse(h.send(.auto(.all)).reply.ok)
        XCTAssertEqual(h.engine.fanWriter.pendingReleases, [1])
    }

    // MARK: P0-2

    func testFailsafeWritesMaximumToAStuckFanWithoutATakeoverOrARetryStorm() {
        let h = EngineHarness(config: longLeases())
        pendingFan1(h)
        h.smc.clearWrites()

        h.overheat(100)
        XCTAssertTrue(h.engine.failsafeStatus.active)
        XCTAssertEqual(h.smc.float("F1Tg"), 5777, "the stuck fan gets its maximum too")
        XCTAssertEqual(h.smc.float("F0Tg"), 5349)
        h.run(5)
        XCTAssertEqual(h.smc.float("F1Tg"), 5777)

        let modeWrites = h.smc.writes(to: "F1md")
        XCTAssertFalse(modeWrites.contains([1]), "no takeover of a fan whose mode key refuses writes")
        // 2 + 5 = 7 s of ticks: back-off slots at 1 and 3 s after the failure (8 s is not reached).
        XCTAssertEqual(modeWrites.count, 2, "one release attempt per back-off slot, not five per tick")
    }

    // MARK: P0-4c

    func testTwoPendingFansAreRetriedOncePerBackOffSlot() {
        let h = EngineHarness(config: longLeases())
        h.connect()
        h.send(.set(fan: 0, rpm: 3000, ttl: 600))
        h.send(.set(fan: 1, rpm: 3000, ttl: 600))
        h.smc.behavior = { key, bytes, _ in (key == "F0md" || key == "F1md") && bytes == [0] ? .fail(0x82) : .apply }
        XCTAssertFalse(h.send(.auto(.all)).reply.ok)
        XCTAssertEqual(h.engine.fanWriter.pendingReleases, [0, 1])
        h.smc.clearWrites()

        var perSecond: [Int] = []
        for _ in 1...20 {
            let before = h.smc.writes.filter { $0.key == "F0md" || $0.key == "F1md" }.count
            h.tick()
            perSecond.append(h.smc.writes.filter { $0.key == "F0md" || $0.key == "F1md" }.count - before)
        }
        let slots = perSecond.enumerated().filter { $0.element > 0 }.map { $0.offset + 1 }
        XCTAssertEqual(slots, [1, 3, 8, 18])
        XCTAssertTrue(perSecond.allSatisfy { $0 <= 2 }, "at most one write per fan per slot: \(perSecond)")
        XCTAssertEqual(h.engine.desiredTickInterval, 1, "the hold check still runs every second")
    }

    // MARK: P0-1 through the engine

    func testTheWatchdogRunsWithNoClientConnected() {
        let h = EngineHarness()
        h.connect()
        h.smc.behavior = { key, bytes, _ in key == "F1md" && bytes == [1] ? .ignore : .apply }
        XCTAssertFalse(h.send(.set(fan: 1, rpm: 3000, ttl: nil)).reply.ok)
        h.engine.connectionClosed(1)
        XCTAssertEqual(h.engine.desiredTickInterval, 1, "a failed takeover keeps the watchdog awake")

        // 20 s later, no client: the late write lands with target 0.
        h.run(20)
        h.smc.behavior = nil
        h.smc.setUInt8("F1md", 1, attributes: 0xD0)
        h.smc.setFloat("F1Tg", 0, attributes: 0xD4)
        h.tick()

        XCTAssertEqual(h.smc.byte("F1md"), 0)
        XCTAssertGreaterThanOrEqual(Double(h.smc.float("F1Tg") ?? 0), 4006 - 1)
        XCTAssertTrue(h.engine.lastError?.contains("fan 1: watchdog: manual without owner") ?? false)
    }

    func testAHeldFanThatStopsIsFlaggedInStatus() {
        let h = EngineHarness(config: longLeases())
        h.smc.spinsToTarget = false
        h.connect()
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 2500, ttl: 600)).reply.ok)
        h.run(Int(FanWriter.watchdogGraceSeconds) + 1)

        let fan = h.send(.status).reply.statusReply?.fans[0]
        XCTAssertEqual(fan?.fault, "stopped while held")
        XCTAssertEqual(fan?.releasePending, false)
        XCTAssertEqual(fan?.fbad, false)
        XCTAssertEqual(Double(h.smc.float("F0Tg") ?? 0), 3749, "safety target")
        XCTAssertEqual(h.smc.byte("F0md"), 1, "the client still holds it")
    }

    // MARK: P0-5 status

    func testStatusReportsAPendingReleaseWithoutALease() {
        let h = EngineHarness(config: longLeases())
        pendingFan1(h)
        h.smc.set("FBAD", type: .hex, attributes: 0xD0, bytes: [0x02])
        h.tick()
        guard let fans = h.send(.status).reply.statusReply?.fans else { return XCTFail("no status") }
        XCTAssertEqual(fans[1].releasePending, true)
        XCTAssertEqual(fans[1].leaseRemainS, 0)
        XCTAssertEqual(fans[1].fbad, true)
        XCTAssertEqual(fans[0].releasePending, false)
        XCTAssertNil(fans[0].fault)
    }

    // MARK: Ftst through the engine

    func testShutdownResetsFtstAtOnce() {
        let smc = MockSMC.appleSilicon()
        smc.setUInt8("Ftst", 0, attributes: 0xD0)
        let h = EngineHarness(smc: smc)
        h.connect()
        h.send(.set(fan: 0, rpm: 3000, ttl: nil))
        XCTAssertEqual(smc.byte("Ftst"), 1)
        h.engine.shutdown(reason: "test")
        XCTAssertEqual(smc.byte("F0md"), 0)
        XCTAssertEqual(smc.byte("Ftst"), 0, "no tick follows a shutdown: the deferred reset happens now")
    }

    func testTheTickPerformsTheDeferredFtstReset() {
        let smc = MockSMC.appleSilicon()
        smc.setUInt8("Ftst", 0, attributes: 0xD0)
        let h = EngineHarness(smc: smc)
        h.connect()
        h.send(.set(fan: 0, rpm: 3000, ttl: nil))
        h.send(.auto(.all))
        XCTAssertEqual(smc.byte("Ftst"), 1)
        h.run(Int(FanWriter.ftstResetDelay))
        XCTAssertEqual(smc.byte("Ftst"), 0)
    }
}
