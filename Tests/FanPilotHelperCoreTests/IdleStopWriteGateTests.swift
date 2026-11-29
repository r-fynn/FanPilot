import FanPilotKit
import XCTest
@testable import FanPilotHelperCore

/// The rule since the 2026-11-27 incident: no manual-mode write ever reaches a fan that reads mode 3
/// (macOS's idle stop), not even while the thermal failsafe is hot, and never one blind (mode unreadable).
final class IdleStopWriteGateTests: XCTestCase {
    private var logs: LogCapture!

    override func setUp() {
        super.setUp()
        logs = LogCapture()
    }

    override func tearDown() {
        logs = nil
        super.tearDown()
    }

    private func config() -> HelperConfig {
        HelperConfig(allowedUIDs: [501], failsafeTempC: 95, leaseMaxSeconds: 120, guardEnabled: false)
    }

    private func manualWrites(_ h: EngineHarness, _ key: FourCC) -> Int {
        h.smc.writes(to: key).filter { $0 == [1] }.count
    }

    /// Failsafe hot, and macOS idle-stops a fan the failsafe holds at maximum: the fan is yielded
    /// (no manual write), the yield is logged CRITICAL once, and the failsafe takes it over again
    /// once macOS spins it.
    func testHotFailsafeYieldsAnOwnedFanThatFlipsToIdleStop() {
        let h = EngineHarness(config: config())
        h.connect()
        h.overheat(97)
        XCTAssertTrue(h.engine.failsafeStatus.active)
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertEqual(h.smc.float("F0Tg"), 5349)

        h.smc.clearWrites()
        h.smc.setUInt8("F0md", 3, attributes: 0xd0)
        h.run(5)
        XCTAssertEqual(manualWrites(h, "F0md"), 0, "no manual write over mode 3, failsafe or not")
        XCTAssertFalse(h.engine.fanWriter.isOwned(0), "yielded to macOS")
        XCTAssertTrue(h.engine.holdList.allSatisfy { $0.fan != 0 })
        XCTAssertEqual(h.smc.byte("F1md"), 1, "the other fan stays at maximum")
        XCTAssertTrue(logs.contains(.critical, "stopped at idle (mode 3)"))
        let loud = logs.lines.filter { $0.0 == .critical && $0.1.contains("mode 3") }.count
        XCTAssertEqual(loud, 1, "said loudly once per episode, not every tick")

        // macOS spins the fan: the failsafe's next tick takes it over again.
        h.smc.setUInt8("F0md", 0, attributes: 0xd0)
        h.tick()
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertEqual(h.smc.float("F0Tg"), 5349)
        XCTAssertTrue(h.engine.fanWriter.isOwned(0))
    }

    /// A fan already idle-stopped when the failsafe trips is never taken over.
    func testHotFailsafeNeverTakesOverAnIdleStoppedFan() {
        let h = EngineHarness(config: config())
        h.connect()
        h.smc.setUInt8("F1md", 3, attributes: 0xd0)
        h.overheat(97)
        h.run(3)
        XCTAssertTrue(h.engine.failsafeStatus.active)
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertEqual(manualWrites(h, "F1md"), 0)
        XCTAssertTrue(h.smc.writes(to: "F1Tg").isEmpty, "nothing at all is written to it")
        XCTAssertTrue(logs.contains(.critical, "fan 1 is stopped at idle by macOS (mode 3)"))
    }

    /// A client's retarget of an owned fan that macOS has since idle-stopped is refused with the
    /// idle-stop text the app treats as a wait, and the hold is dropped at once.
    func testClientSetOnAnOwnedFanThatFlippedToIdleStopIsRefusedWithoutWriting() {
        let h = EngineHarness(config: config())
        h.connect()
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: 100)).reply.ok)
        h.smc.clearWrites()
        h.smc.setUInt8("F0md", 3, attributes: 0xd0)

        let reply = h.send(.set(fan: 0, rpm: 3500, ttl: 100)).reply
        XCTAssertEqual(reply.err, .modeRejected)
        XCTAssertTrue(reply.msg?.contains("stopped this fan at idle") == true, reply.msg ?? "")
        XCTAssertEqual(manualWrites(h, "F0md"), 0)
        XCTAssertTrue(h.engine.holdList.isEmpty)
        XCTAssertEqual(h.send(.heartbeat(ttl: 100)).reply.heartbeatOwned, [])
    }

    /// Outside the failsafe the 1 Hz reassertion yields an idle-stopped fan as before.
    func testReassertionWithoutFailsafeStillYields() {
        let h = EngineHarness(config: config())
        h.connect()
        XCTAssertTrue(h.send(.set(fan: 0, rpm: 3000, ttl: 100)).reply.ok)
        h.smc.clearWrites()
        h.smc.setUInt8("F0md", 3, attributes: 0xd0)
        h.tick()
        XCTAssertEqual(manualWrites(h, "F0md"), 0)
        XCTAssertFalse(h.engine.fanWriter.isOwned(0))
    }

    /// The failsafe with a fan whose mode cannot be read: no manual write to it.
    func testHotFailsafeWritesNothingToAFanWithAnUnreadableMode() {
        let h = EngineHarness(config: config())
        h.connect()
        h.smc.set("F1md", type: .ui16, attributes: 0xD0, bytes: [0, 0])
        h.overheat(97)
        h.run(2)
        XCTAssertTrue(h.engine.failsafeStatus.active)
        XCTAssertEqual(h.smc.byte("F0md"), 1)
        XCTAssertTrue(h.smc.writes(to: "F1md").isEmpty)
        XCTAssertTrue(h.smc.writes(to: "F1Tg").isEmpty)
    }
}
