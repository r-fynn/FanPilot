import FanPilotKit
import Foundation

// The only code in FanPilot that writes fan keys (docs/SPEC.md 2.7 - 2.9).
//
// Safety properties, all enforced here and covered by tests against a mock SMC:
//  - Every write goes through `writeKey`, which only accepts the keys this fan's backend needs
//    (target, mode byte, `Ftst`, `FS! `). `F<n>Mn` / `F<n>Mx` can never be written.
//  - Every target is clamped to the fan's LIVE `[F<n>Mn, F<n>Mx]`; callers cannot supply limits.
//  - Every write is read back. The SMC can accept a write of the wrong size and silently do
//    nothing; here a mismatch throws and a value that does not stick is an error.
//  - Release writes the mode byte (back to auto) FIRST and verifies it; nothing else matters if that
//    fails, so a failed release stays "pending" and is retried until it works.
//  - A fan that was switched to manual mode but never received its target is switched back to auto
//    immediately: manual mode with a zero target would stop the fan.
//
// A `FanWriter` is NOT thread-safe. The helper drives it from one serial queue.

// MARK: - Errors

public enum FanWriterError: Error, Equatable, Sendable, CustomStringConvertible {
    case noSuchFan(Int)
    /// The fan has no usable backend (monitor-only).
    case notControllable(fan: Int, reason: String)
    case invalidRPM(Double)
    /// `F<n>Mn` / `F<n>Mx` could not be read or look implausible; without limits nothing is written.
    case limitsUnavailable(fan: Int, detail: String)
    /// The mode byte (or `FS! ` bit) would not stick. `detail` includes the SMC result byte if any.
    case modeRejected(fan: Int, detail: String)
    /// The target would not stick (or cannot be encoded).
    case targetRejected(fan: Int, detail: String)
    case notOwned(fan: Int)
    /// Internal guard: an attempt to write a key the fan's backend does not use.
    case forbiddenKey(FourCC)

    public var description: String {
        switch self {
        case .noSuchFan(let i): return "no fan \(i)"
        case .notControllable(let i, let why): return "fan \(i) cannot be controlled: \(why)"
        case .invalidRPM(let v): return "invalid RPM value \(v)"
        case .limitsUnavailable(let i, let why): return "fan \(i) limits unavailable: \(why)"
        case .modeRejected(let i, let why): return "fan \(i) rejected manual mode: \(why)"
        case .targetRejected(let i, let why): return "fan \(i) rejected the target: \(why)"
        case .notOwned(let i): return "fan \(i) is not under FanPilot control"
        case .forbiddenKey(let k): return "refusing to write \(k): not a key this backend uses"
        }
    }

    /// True for a refusal because macOS has the fan stopped at idle (mode 3).
    public var isIdleStop: Bool {
        if case .modeRejected(_, let detail) = self { return detail == FanWriter.idleStopDetail }
        return false
    }

    /// The protocol error code a client sees for this failure.
    public var wireCode: WireErrorCode {
        switch self {
        case .noSuchFan: return .noSuchFan
        case .notControllable: return .monitorOnly
        case .invalidRPM: return .badRequest
        case .limitsUnavailable: return .ioError
        case .modeRejected: return .modeRejected
        case .targetRejected: return .targetRejected
        case .notOwned: return .ioError
        case .forbiddenKey: return .ioError
        }
    }
}

// MARK: - Policy and results

/// How hard the writer tries before giving up (docs/SPEC.md 2.7 / 2.8). Tests inject a no-op
/// sleeper; the production values are the specified ones.
public struct RetryPolicy: Equatable, Sendable {
    public var modeAttempts = 8
    public var modeBackoff: TimeInterval = 0.25
    public var targetAttempts = 3
    public var targetBackoff: TimeInterval = 0.1
    public var releaseAttempts = 5
    public var releaseBackoff: TimeInterval = 0.2
    /// Attempts for re-asserting a mode the OS reverted; short, because this runs every second.
    public var reassertAttempts = 3
    public var reassertBackoff: TimeInterval = 0.1
    /// Pause before the mode is read once more after a takeover gave up. Measured on an M4 Pro: a
    /// mode write the SMC reported as failed (0x82) landed later anyway and left the fan in manual
    /// mode with target 0. A fifth of a second is long enough to see it, short enough for a request.
    public var engageSettle: TimeInterval = 0.2

    public init() {}
    public static let standard = RetryPolicy()
}

/// Result of a successful takeover or retarget.
public struct FanWrite: Equatable, Sendable {
    public var requested: Double
    public var applied: Double
    public var clamped: Bool
    public var minRPM: Double
    public var maxRPM: Double

    public init(requested: Double, applied: Double, clamped: Bool, minRPM: Double, maxRPM: Double) {
        self.requested = requested
        self.applied = applied
        self.clamped = clamped
        self.minRPM = minRPM
        self.maxRPM = maxRPM
    }
}

public enum ReleaseOutcome: Equatable, Sendable {
    case released
    /// Nothing to release (the fan was not owned).
    case notOwned
    /// The mode byte would not go back to auto; it is retried by `retryPendingReleases`.
    case pending(detail: String)
}

public enum ReassertOutcome: Equatable, Sendable {
    case ok
    case notOwned
    /// `DICT` says the OS is ducking the fans; we do not fight it.
    case skippedDICT
    case readFailed(String)
    /// The OS had changed mode or target; we wrote them back.
    case corrected(String)
    case correctionFailed(String)
    /// The OS keeps reverting us (10 corrections within 60 s); the fan was released to auto.
    case overrideDetected(corrections: Int)
    /// macOS stopped the fan at idle (mode 3); it was released rather than forced back to manual.
    case yieldedToIdleStop
}

/// What the writer remembers about a fan it controls.
public struct HardwareOwnership: Equatable, Sendable {
    public let fan: Int
    /// Mode byte before our first write (informational; release always goes to auto).
    public var originalMode: UInt8?
    /// Raw bytes of `F<n>Tg` before our first write; written back best-effort after release.
    public var originalTarget: [UInt8]?
    /// We attempted to write `F<n>Tg` (so release has something to put back).
    public var targetWritten = false
    /// The target we last wrote and verified; the reassertion loop compares against it.
    public var appliedRPM: Double?
    /// Times of recent corrections (anti-fight, docs/SPEC.md 2.9).
    public var correctionTimes: [TimeInterval] = []
    /// The release to auto did not stick yet.
    public var releasePending = false
    /// When the release first failed (for the "release stuck after N s" log line).
    public var pendingSince: TimeInterval?
    /// Periodic retries of a pending release so far, and when the next one is due
    /// (`FanWriter.pendingRetryDelays`).
    public var pendingRetries = 0
    public var nextRetryAt: TimeInterval?
    /// The last target written to the log at info level (see `FanWriter.logStepFraction`).
    public var lastLoggedRPM: Double?
}

// MARK: - Writer

public final class FanWriter {
    /// Corrections within `fightWindow` that count as the OS fighting us.
    public static let fightLimit = 10
    public static let fightWindow: TimeInterval = 60
    /// Reassertion tolerance in RPM (docs/SPEC.md 2.9).
    public static let reassertToleranceRPM = 2.0
    /// A written target must read back within this many RPM (docs/SPEC.md 2.7 step 4).
    public static let readbackToleranceRPM = 1.0

    public let smc: SMCClient
    public private(set) var topology: FanTopology
    public var retry: RetryPolicy

    /// True while the thermal failsafe is hot: every safety target is then the fan's live maximum
    /// instead of `stuckReleaseFraction` of its range. Set by the engine.
    public var emergency = false

    private let sleeper: (TimeInterval) -> Void
    private let clock: () -> TimeInterval
    private var owned: [Int: HardwareOwnership] = [:]
    /// We wrote `Ftst = 1` and have not reset it yet.
    private var ftstActive = false
    /// When the deferred `Ftst = 0` is due (see `ftstResetDelay`); nil if none is scheduled.
    private var ftstResetDue: TimeInterval?
    private var dictSkipLogged = false
    /// Watchdog state per fan index (see `sweep`).
    private var watch: [Int: WatchState] = [:]
    /// Last time a mode write to manual was attempted (or refused before writing).
    private var lastEngageAt: TimeInterval?

    /// - Parameter clock: monotonic seconds, for the pending-release back-off, the watchdog and the
    ///   deferred `Ftst` reset. The engine passes its own clock so tests can drive it.
    public init(smc: SMCClient, topology: FanTopology, retry: RetryPolicy = .standard,
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.smc = smc
        self.topology = topology
        self.retry = retry
        self.sleeper = sleep
        self.clock = clock
    }

    /// Replaces the topology after re-discovery (wake). Ownership records are kept.
    public func updateTopology(_ topology: FanTopology) {
        self.topology = topology
    }

    // MARK: Inspection

    public var ownedFans: [Int] { owned.keys.sorted() }

    public func isOwned(_ fan: Int) -> Bool { owned[fan] != nil }

    public func ownership(of fan: Int) -> HardwareOwnership? { owned[fan] }

    public var pendingReleases: [Int] {
        owned.filter { $0.value.releasePending }.keys.sorted()
    }

    // MARK: Limits

    /// Clamps `rpm` to the fan's live limits. `clamped` is true only if the (integer-rounded) request
    /// had to move; rounding alone is not clamping.
    public func clamp(fan index: Int, rpm: Double) throws -> FanWrite {
        _ = try controllableFan(index)
        guard rpm.isFinite, rpm >= 0 else { throw FanWriterError.invalidRPM(rpm) }
        let limits = try FanKeyReader.limits(smc: smc, fan: index)
        let rounded = rpm.rounded()
        let applied = min(max(rounded, limits.min), limits.max)
        return FanWrite(requested: rpm, applied: applied, clamped: applied != rounded,
                        minRPM: limits.min, maxRPM: limits.max)
    }

    // MARK: Takeover (docs/SPEC.md 2.7)

    /// Puts the fan in manual mode (steps 0, 2 and 3) without setting a target. Used by `takeover`
    /// and by the Phase 0 self-test, which needs the mode flip on its own.
    ///
    /// On failure a fan that was not owned before is released again before the error is thrown.
    public func engageManualMode(fan index: Int) throws {
        let info = try controllableFan(index)
        try finishPendingRelease(info)
        try engage(info, attempts: retry.modeAttempts, backoff: retry.modeBackoff)
    }

    /// Takes over (or retargets) a fan: clamp, manual mode, target, read back. Idempotent: if the
    /// fan is already ours and still in manual mode the mode write is skipped.
    @discardableResult
    public func takeover(fan index: Int, rpm: Double) throws -> FanWrite {
        let info = try controllableFan(index)
        let plan = try clamp(fan: index, rpm: rpm)
        try finishPendingRelease(info)
        let wasOwned = owned[index] != nil

        // The app re-sends its target every heartbeat to renew the lease. When the hardware already
        // holds exactly that target there is nothing to write: rewriting would only add SMC traffic
        // and a log line every 5 s for as long as a fixed speed is held.
        if wasOwned, owned[index]?.appliedRPM == plan.applied, isHolding(info, rpm: plan.applied) {
            HelperLog.debug("fan \(index): target \(Int(plan.applied)) RPM already in place")
            return plan
        }

        let wroteMode = try engage(info, attempts: retry.modeAttempts, backoff: retry.modeBackoff)
        do {
            try writeTarget(info, rpm: plan.applied)
        } catch {
            // Manual mode with the wrong (probably zero) target could stop the fan: back to auto now.
            if !wasOwned {
                _ = release(fan: index, reason: "takeover failed after mode switch: \(error)")
            }
            throw error
        }
        owned[index]?.appliedRPM = plan.applied
        let text = "fan \(index): target \(Int(plan.applied)) RPM (requested \(rpm), limits \(Int(plan.minRPM))...\(Int(plan.maxRPM)))"
        if !wasOwned || wroteMode || isLogWorthy(fan: index, rpm: plan.applied, span: plan.maxRPM - plan.minRPM) {
            HelperLog.info(text)
            owned[index]?.lastLoggedRPM = plan.applied
        } else {
            HelperLog.debug(text)
        }
        return plan
    }

    /// A client ramp retargets every second; logging each step filled the log with hundreds of lines
    /// per minute that say nothing an incident review needs. A target is logged when it is at least
    /// this fraction of the fan's range away from the last LOGGED one (so a slow ramp still shows up
    /// every few percent), on takeover and whenever the mode had to be (re)written.
    public static let logStepFraction = 0.02

    private func isLogWorthy(fan index: Int, rpm: Double, span: Double) -> Bool {
        guard let logged = owned[index]?.lastLoggedRPM else { return true }
        return abs(rpm - logged) >= Self.logStepFraction * max(span, 1)
    }

    /// Retargets a fan that is already ours.
    @discardableResult
    public func setTarget(fan index: Int, rpm: Double) throws -> FanWrite {
        guard owned[index] != nil else { throw FanWriterError.notOwned(fan: index) }
        return try takeover(fan: index, rpm: rpm)
    }

    // MARK: Release (docs/SPEC.md 2.8)

    /// Returns a fan to system control. Writes the mode byte to auto FIRST and verifies it; never throws.
    /// - Parameter attempts: overrides the retry count (the periodic retry uses one).
    @discardableResult
    public func release(fan index: Int, reason: String, attempts: Int? = nil) -> ReleaseOutcome {
        guard var record = owned[index] else { return .notOwned }
        // Releasing never depends on discovery's verdict: a fan that was downgraded to monitor-only
        // after we took it (a failed limit read after wake, FBAD) still has to go back to auto.
        guard let info = recoveryInfo(for: index) else {
            HelperLog.warning("fan \(index): no mode key left to release; dropping the ownership record")
            owned[index] = nil
            return .notOwned
        }
        if record.releasePending {
            HelperLog.debug("fan \(index): releasing to auto (\(reason))")   // a retry: keep the log quiet
        } else {
            HelperLog.info("fan \(index): releasing to auto (\(reason))")
        }

        // 1. Mode back to auto, verified. Nothing is more important than this write. If the fan
        // already reads as auto (a takeover whose mode write never stuck) there is nothing to undo,
        // and hammering a key that refuses writes would only leave a release "pending" forever.
        let result: String?
        if FanKeyReader.isSystemControlled(FanKeyReader.mode(smc: smc, fan: info)) {
            result = nil
        } else {
            result = retrying(attempts ?? retry.releaseAttempts, backoff: retry.releaseBackoff) { _ in
                try self.writeMode(info, manual: false)
                let mode = FanKeyReader.mode(smc: self.smc, fan: info)
                return FanKeyReader.isSystemControlled(mode) ? nil : "mode reads \(mode.map(String.init) ?? "unreadable") after writing auto"
            }
        }
        if let failure = result {
            let firstFailure = !record.releasePending
            let now = clock()
            if firstFailure {
                record.releasePending = true
                record.pendingSince = now
                record.pendingRetries = 0
            } else {
                record.pendingRetries += 1
            }
            let delays = Self.pendingRetryDelays
            record.nextRetryAt = now + delays[min(firstFailure ? 0 : record.pendingRetries, delays.count - 1)]
            owned[index] = record
            holdSafeSpeedWhileStuck(info, record: record)
            // Logged loudly once; the retries stay quiet so a stuck key cannot flood the log.
            if firstFailure {
                HelperLog.critical("fan \(index): cannot return to auto (\(failure)); will keep retrying [\(snapshotText(info))]")
            } else {
                HelperLog.debug("fan \(index): release still pending (\(failure))")
            }
            return .pending(detail: failure)
        }
        if record.releasePending, let since = record.pendingSince {
            HelperLog.info("fan \(index): release stuck after \(Int((clock() - since).rounded())) s; back in system control now")
        }

        // 2. Best effort: put the pre-takeover target back. The firmware ignores it in auto mode.
        // Only if we wrote one: a failed takeover that never got that far leaves the key alone. And
        // never a value below the fan's minimum: that is macOS's idle-stop 0, pointless in auto and
        // a stopped fan if the mode write we just verified is undone by a late-landing one.
        if record.targetWritten, let original = record.originalTarget, let tgKey = SMCKeys.fan(index, .target) {
            if isRestorable(original, key: tgKey, info: info) {
                do { try writeKey(tgKey, original, fan: info) } catch {
                    HelperLog.debug("fan \(index): could not restore original target: \(error)")
                }
            } else {
                HelperLog.debug("fan \(index): original target is below the fan minimum; not restored")
            }
        }
        owned[index] = nil

        // 3. Last fan out: undo the Ftst unlock we set, but not right away (`ftstResetDelay`).
        if ftstActive, owned.isEmpty {
            ftstResetDue = clock() + Self.ftstResetDelay
        }
        return .released
    }

    /// True if `bytes` (the original target) decode to an RPM at or above the fan's live minimum.
    private func isRestorable(_ bytes: [UInt8], key: FourCC, info: FanInfo) -> Bool {
        guard let live = try? smc.keyInfo(key), let limits = liveLimits(info) else { return false }
        let value = SMCValue(key: key, info: live, bytes: bytes)
        guard let rpm = FanKeyReader.rpm(from: value) else { return false }
        return rpm >= limits.min
    }

    /// Back-off of the periodic retries of a pending release, in seconds after the previous attempt;
    /// the last step repeats. Measured on an M4 Pro: a refused `F1Md` stayed refused for 42 minutes,
    /// and retrying it every tick (five writes with sleeps each time) only added SMC traffic and blocked
    /// the engine queue. The read-only safety check (`sweep`) still runs every second.
    public static let pendingRetryDelays: [TimeInterval] = [1, 2, 5, 10]

    /// `Ftst = 0` waits this long after the last owned fan was released. Measured on an M4 Pro: a
    /// failing takeover of one fan and the release of the other toggled `Ftst` 1/0/1/0/1 within five
    /// seconds, right before fan 1 ended up stuck in manual mode with `FBAD` latched. A re-take inside
    /// the window keeps the unlock as it is.
    public static let ftstResetDelay: TimeInterval = 5

    /// Share of the fan's range held while a release cannot stick (see `holdSafeSpeedWhileStuck`).
    public static let stuckReleaseFraction = 0.6

    /// A fan whose release is refused stays in manual mode at whatever target it had, which can be 0:
    /// measured on an M4 Pro, a takeover racing macOS's idle fan-stop (mode 3) left fan 1 in manual
    /// with target 0, every write to `F1Md` refused (SMC 0x82), and the fan stopped under load for
    /// 42 minutes. Until auto sticks, keep such a fan at a cooling speed (`safeTarget`). Best effort;
    /// the retries continue.
    private func holdSafeSpeedWhileStuck(_ info: FanInfo, record: HardwareOwnership) {
        guard FanKeyReader.mode(smc: smc, fan: info) == 1 else { return }
        _ = ensureSafeTarget(info, applied: record.appliedRPM, why: "release pending")
    }

    /// The speed for a fan in manual mode that nobody is steering properly: the fan's live maximum
    /// while the failsafe is hot, else the last applied target or `stuckReleaseFraction` of the
    /// range, whichever is higher. Nil if no plausible limits can be read.
    public func safeTarget(fan index: Int, applied: Double? = nil) -> Double? {
        guard let info = recoveryInfo(for: index) else { return nil }
        return safeTarget(info, applied: applied)
    }

    private func safeTarget(_ info: FanInfo, applied: Double?) -> Double? {
        guard let limits = liveLimits(info) else { return nil }
        if emergency { return limits.max }
        let floor = limits.min + Self.stuckReleaseFraction * (limits.max - limits.min)
        return min(max(applied ?? 0, floor), limits.max).rounded()
    }

    /// The fan's live limits. A `FanInfo` built for recovery has 0/0 (discovery distrusted the fan),
    /// so the keys are read every time; the discovered values are only a fallback.
    private func liveLimits(_ info: FanInfo) -> (min: Double, max: Double)? {
        if let live = try? FanKeyReader.limits(smc: smc, fan: info.index) { return live }
        return info.maxRPM > info.minRPM && info.minRPM > 0 ? (info.minRPM, info.maxRPM) : nil
    }

    private func currentTarget(_ index: Int) -> Double? {
        guard let key = SMCKeys.fan(index, .target), let value = try? smc.read(key) else { return nil }
        return FanKeyReader.rawRPM(from: value).flatMap { $0.isFinite ? $0 : nil }
    }

    /// Writes the safety target unless the fan already holds at least that much.
    /// - Returns: the target written, or nil if nothing was written (already safe, or it failed).
    private func ensureSafeTarget(_ info: FanInfo, applied: Double?, why: String) -> Double? {
        guard let safe = safeTarget(info, applied: applied) else {
            HelperLog.critical("fan \(info.index): \(why) and no plausible limits to compute a safety target [\(snapshotText(info))]")
            return nil
        }
        if let current = currentTarget(info.index), current >= safe - Self.readbackToleranceRPM { return nil }
        do {
            try writeTarget(info, rpm: safe)
            HelperLog.warning("fan \(info.index): \(why); holding \(Int(safe)) RPM so it never sits stopped")
            return safe
        } catch {
            HelperLog.critical("fan \(info.index): \(why) and the safety target was refused too: \(error) [\(snapshotText(info))]")
            return nil
        }
    }

    /// Writes the safety target (the maximum while `emergency`) to a fan whose release is pending,
    /// if it reads manual. No mode write and no release attempt: the failsafe uses this so that a
    /// stuck fan gets its maximum without a takeover that cannot work.
    /// - Returns: true if the fan is pending and in manual mode (whether or not a write was needed).
    @discardableResult
    public func holdStuckFan(_ index: Int) -> Bool {
        guard let record = owned[index], record.releasePending, let info = recoveryInfo(for: index),
              FanKeyReader.mode(smc: smc, fan: info) == 1 else { return false }
        _ = ensureSafeTarget(info, applied: record.appliedRPM, why: "release pending")
        return true
    }

    /// One line for CRITICAL logs: mode, target, actual, `Ftst` and `FBAD`, as read right now.
    public func snapshotText(fan index: Int) -> String {
        guard let info = recoveryInfo(for: index) else { return "fan \(index): no mode key" }
        return snapshotText(info)
    }

    private func snapshotText(_ info: FanInfo) -> String {
        func rpm(_ suffix: SMCKeys.FanSuffix) -> String {
            guard let key = SMCKeys.fan(info.index, suffix), let value = try? smc.read(key),
                  let v = FanKeyReader.rawRPM(from: value) else { return "?" }
            return FanKeyReader.rpmText(v)
        }
        let mode = FanKeyReader.mode(smc: smc, fan: info).map(String.init) ?? "?"
        let ftst = (try? smc.read(SMCKeys.fanTest)).flatMap { $0.bytes.first }.map(String.init) ?? "-"
        let fbad = Self.fbadMask(smc).map { String(format: "0x%02X", $0) } ?? "-"
        return "mode \(mode), target \(rpm(.target)), actual \(rpm(.actual)), Ftst \(ftst), FBAD \(fbad)"
    }

    /// `FBAD`: bit n set means the SMC flags fan n as faulty. Nil if the key is missing.
    static func fbadMask(_ smc: SMCClient) -> UInt32? {
        guard let value = try? smc.read(SMCKeys.badFans), !value.bytes.isEmpty, value.bytes.count <= 4 else { return nil }
        return value.bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// True if `FBAD` flags this fan; nil if the key is missing.
    public func fbadFlag(fan index: Int) -> Bool? {
        Self.fbadMask(smc).map { $0 & (1 << UInt32(index)) != 0 }
    }

    @discardableResult
    public func releaseAll(reason: String) -> [Int: ReleaseOutcome] {
        var outcomes: [Int: ReleaseOutcome] = [:]
        for index in ownedFans {
            outcomes[index] = release(fan: index, reason: reason)
        }
        return outcomes
    }

    /// Releases a fan we have no record of if its hardware mode is not auto (or cannot be read).
    /// This is the startup / `auto all` recovery path after a crash that left a fan in manual mode.
    /// - Returns: nil if the fan was already in auto and nothing was written.
    @discardableResult
    public func forceRelease(fan index: Int, reason: String) -> ReleaseOutcome? {
        if owned[index] != nil { return release(fan: index, reason: reason) }
        guard let info = recoveryInfo(for: index) else { return nil }
        if FanKeyReader.isSystemControlled(FanKeyReader.mode(smc: smc, fan: info)) { return nil }
        owned[index] = HardwareOwnership(fan: index)
        return release(fan: index, reason: reason)
    }

    /// Startup and recovery: every fan that has a mode key and is not in auto goes back to auto, and a
    /// leftover `Ftst = 1` is cleared. Returns the fans that needed it.
    ///
    /// This deliberately does not look at `topology.controllableFans`. Writing mode 0 is always safe,
    /// and the fans that discovery distrusts (an unreadable limit, FBAD, a missing target key) are
    /// exactly the ones that may be stuck in manual mode.
    /// - Parameter keeping: owned fans the caller still holds on purpose (fans parked over a sleep).
    @discardableResult
    public func releaseStaleState(reason: String, keeping: Set<Int> = []) -> [Int] {
        var touched: [Int] = []
        for index in recoveryIndices() where !(keeping.contains(index) && owned[index] != nil)
            && forceRelease(fan: index, reason: reason) != nil {
            touched.append(index)
        }
        if owned.isEmpty,
           let value = try? smc.read(SMCKeys.fanTest), value.bytes == [1],
           let key = try? smc.keyInfo(SMCKeys.fanTest), key.type == .ui8, key.size == 1, key.isWritable {
            // Only we ever set Ftst (as part of a takeover), so a stale 1 is ours to clear.
            do {
                try smc.write(SMCKeys.fanTest, bytes: [0])
                ftstActive = false
                ftstResetDue = nil
                HelperLog.info("cleared leftover Ftst")
            } catch {
                HelperLog.warning("could not clear leftover Ftst: \(error)")
            }
        }
        return touched
    }

    /// Performs the deferred `Ftst = 0` once `ftstResetDelay` has passed since the last release
    /// (`force`: now, for shutdown, sleep and one-shot tools). Never while any fan is owned, which
    /// includes a pending release: the unlock may be what lets that fan's mode write land.
    public func resetFtstIfDue(now: TimeInterval, force: Bool = false) {
        guard ftstActive, owned.isEmpty else {
            if !owned.isEmpty { ftstResetDue = nil }
            return
        }
        let due = ftstResetDue ?? now
        guard force || now >= due else { return }
        guard let key = try? smc.keyInfo(SMCKeys.fanTest), key.type == .ui8, key.size == 1, key.isWritable else {
            ftstActive = false
            ftstResetDue = nil
            return
        }
        do {
            try smc.write(SMCKeys.fanTest, bytes: [0])
            ftstActive = false
            ftstResetDue = nil
        } catch {
            HelperLog.warning("could not reset Ftst: \(error)")
            ftstResetDue = now + Self.ftstResetDelay
        }
    }

    /// True while a deferred `Ftst = 0` is waiting.
    public var ftstResetPending: Bool { ftstActive && ftstResetDue != nil }

    /// Fan indices worth checking for a stuck mode byte: `FNum` (at most ten), or all ten single-digit
    /// slots if `FNum` cannot be read. Never relies on discovery.
    public func recoveryIndices() -> [Int] {
        var count = Constants.maxFanIndex + 1
        if let n = try? smc.readNumber(SMCKeys.fanCount), n.isFinite, n >= 1, n <= 64 {
            count = min(Int(n), Constants.maxFanIndex + 1)
        }
        let known = topology.fans.map(\.index)
        return Array(Set(Array(0..<count) + known + owned.keys)).filter { $0 >= 0 && $0 <= Constants.maxFanIndex }.sorted()
    }

    /// True if a mode key exists for this fan, so that `forceRelease` can put it back to auto.
    public func canRecover(fan index: Int) -> Bool { recoveryInfo(for: index) != nil }

    /// What is needed to write "auto" for a fan: the discovered backend if it is usable, else a
    /// backend derived directly from the live key infos (writable one-byte `md` / `Md`, or `FS! `).
    private func recoveryInfo(for index: Int) -> FanInfo? {
        let known = topology.fan(index)
        if let known, known.backend.canControl { return known }
        guard (0...Constants.maxFanIndex).contains(index) else { return nil }
        func make(_ backend: FanBackend) -> FanInfo {
            FanInfo(index: index, name: known?.name ?? "Fan \(index + 1)", minRPM: known?.minRPM ?? 0,
                    maxRPM: known?.maxRPM ?? 0, backend: backend, hasFtst: false)
        }
        for suffix in [SMCKeys.FanSuffix.modeLower, .modeUpper] {
            if let key = SMCKeys.fan(index, suffix), let info = try? smc.keyInfo(key),
               info.type == .ui8, info.size == 1, info.isWritable {
                return make(.appleSiliconMd(modeKey: key.string))
            }
        }
        // Plain Intel: the shared bitmask, but only for a fan discovery saw (it would be touched for nothing otherwise).
        if known != nil, let bits = try? smc.keyInfo(SMCKeys.fanForceBits), bits.size == 2, bits.isWritable {
            return make(.intelForced)
        }
        return nil
    }

    /// Retries releases that have not stuck yet, one attempt each.
    /// - Parameter now: only fans whose back-off slot (`pendingRetryDelays`) has come are retried;
    ///   nil retries every pending fan at once.
    @discardableResult
    public func retryPendingReleases(now: TimeInterval? = nil) -> [Int: ReleaseOutcome] {
        var outcomes: [Int: ReleaseOutcome] = [:]
        for index in pendingReleases {
            if let now, let due = owned[index]?.nextRetryAt, now < due { continue }
            outcomes[index] = release(fan: index, reason: "retrying pending release", attempts: 1)
        }
        return outcomes
    }

    // MARK: Watchdog

    /// Why the watchdog flagged a fan. The raw value is what the status reply carries.
    public enum Fault: String, Equatable, Sendable {
        /// Manual mode with no verified FanPilot target (a late-landing mode write, another tool).
        case manualWithoutOwner = "manual without owner"
        /// Manual mode with a target below the fan's minimum: the fan stops.
        case targetBelowMinimum = "target below minimum"
        /// Held in manual mode but turning slower than `watchdogStoppedRPM` for `watchdogGraceSeconds`.
        case stoppedWhileHeld = "stopped while held"
        /// The SMC flags the fan as faulty (latched until reboot, measured on an M4 Pro).
        case fbad = "FBAD"
    }

    /// A held fan turning slower than this is treated as stopped. Measured on an M4 Pro: a running
    /// fan never reads below its 2317 RPM minimum, a stopped one reads 0.
    public static let watchdogStoppedRPM = 300.0
    /// How long a held fan may read stopped before it is a fault: spin-up from 0 to the minimum
    /// takes a few seconds, and a false alarm would cost the user's trust in the real one.
    public static let watchdogGraceSeconds: TimeInterval = 10
    /// The engine keeps ticking every second for this long after any takeover attempt, with or
    /// without clients: the incident's stuck fan appeared right after a failed takeover.
    public static let watchdogActiveSeconds: TimeInterval = 60

    private struct WatchState {
        var lowSince: TimeInterval?
        var fault: Fault?
    }

    /// The watchdog's verdict for a fan, if any.
    public func fault(of index: Int) -> Fault? { watch[index]?.fault }

    /// True while the engine should keep its 1 Hz tick for the writer's sake: shortly after a
    /// takeover attempt, while a release is pending, a fault is raised or a stopped held fan is being
    /// timed, or a deferred `Ftst` reset is waiting.
    public func needsFrequentChecks(now: TimeInterval) -> Bool {
        if let last = lastEngageAt, now - last < Self.watchdogActiveSeconds { return true }
        if !pendingReleases.isEmpty || ftstResetPending { return true }
        return watch.values.contains { $0.fault != nil || $0.lowSince != nil }
    }

    /// The safety net under everything else, run every tick for every fan with a mode key, owned or
    /// not. Reads mode, target, actual speed and `FBAD`; for a fan in manual mode that
    ///  - has no verified FanPilot target (not owned, or owned without one),
    ///  - has a target below its live minimum, or
    ///  - is owned or held and reads below `watchdogStoppedRPM` for `watchdogGraceSeconds`,
    /// it writes the safety target (`safeTarget`), then returns the fan to auto unless the engine
    /// holds it, and logs CRITICAL with a snapshot once per episode. A pending release is held at the
    /// safety target here every second; its writes to auto follow `pendingRetryDelays`.
    ///
    /// Measured on an M4 Pro: after a failed takeover a mode write landed late and left fan 1 in
    /// manual with target 0 and 0 RPM for 42 minutes; nothing in FanPilot looked at it again.
    ///
    /// - Parameter held: fans the engine holds for a client or the failsafe; these are never released here.
    /// - Returns: the faults raised in this pass (new or changed).
    @discardableResult
    public func sweep(now: TimeInterval, held: Set<Int>) -> [Int: Fault] {
        var raised: [Int: Fault] = [:]
        let badMask = Self.fbadMask(smc)
        // While the OS ducks the fans (`DICT`) a low target is its doing, as in `reassertAll`; only a
        // fan that has actually stopped (`stoppedWhileHeld`) is acted on then.
        let ducking = topology.hasDICT && FanKeyReader.dictFlag(smc: smc) == true
        let indices = recoveryIndices()
        for index in watch.keys where !indices.contains(index) { watch[index] = nil }
        for index in indices {
            guard let info = recoveryInfo(for: index) else {
                watch[index] = nil
                continue
            }
            var state = watch[index] ?? WatchState()
            let mode = FanKeyReader.mode(smc: smc, fan: info)
            let target = currentTarget(index)
            let actual = try? FanKeyReader.readRPM(smc: smc, fan: index, suffix: .actual)
            let record = owned[index]
            let manual = mode == 1

            if manual, record != nil || held.contains(index), let actual, actual < Self.watchdogStoppedRPM {
                if state.lowSince == nil { state.lowSince = now }
            } else {
                state.lowSince = nil
            }

            var problem: Fault?
            if manual {
                if record == nil || (record?.appliedRPM == nil && record?.releasePending == false) {
                    problem = .manualWithoutOwner
                } else if !ducking, let target, let limits = liveLimits(info), target < limits.min - Self.readbackToleranceRPM {
                    problem = .targetBelowMinimum
                }
                if let since = state.lowSince, now - since >= Self.watchdogGraceSeconds {
                    problem = .stoppedWhileHeld
                }
            }

            if let problem {
                if state.fault != problem {
                    HelperLog.critical("fan \(index): watchdog: \(problem.rawValue) [\(snapshotText(info))]")
                    raised[index] = problem
                }
                state.fault = problem
                watch[index] = state
                secure(info, record: record, held: held.contains(index), why: "watchdog: \(problem.rawValue)")
            } else {
                let stuck = manual && record?.releasePending == true
                if stuck, let record { holdSafeSpeedWhileStuck(info, record: record) }
                let bad = badMask.map { $0 & (1 << UInt32(index)) != 0 } ?? false
                // A fault whose release is still pending is not over just because the safety target holds.
                let keep = stuck && state.fault != nil && state.fault != .fbad
                let next: Fault? = keep ? state.fault : (bad ? .fbad : nil)
                if next != state.fault {
                    if next == .fbad {
                        HelperLog.critical("fan \(index): FBAD flags this fan as faulty [\(snapshotText(info))]")
                        raised[index] = .fbad
                    } else if let old = state.fault {
                        HelperLog.info("fan \(index): watchdog: \(old.rawValue) cleared [\(snapshotText(info))]")
                    }
                }
                state.fault = next
                watch[index] = state
            }
        }
        return raised
    }

    /// The watchdog's action: a safe target first (so a late-landing mode write can never leave the
    /// fan at 0), then back to auto unless the engine holds the fan. A pending release is not retried
    /// here; `retryPendingReleases` does that on its back-off.
    private func secure(_ info: FanInfo, record: HardwareOwnership?, held: Bool, why: String) {
        let index = info.index
        if let written = ensureSafeTarget(info, applied: record?.appliedRPM, why: why),
           owned[index] != nil, owned[index]?.releasePending == false {
            // The safety target is now what we hold; reassertion must not "correct" it back down.
            owned[index]?.appliedRPM = written
        }
        guard !held else { return }
        if let record {
            if !record.releasePending { _ = release(fan: index, reason: why) }
        } else {
            _ = forceRelease(fan: index, reason: why)
        }
    }

    // MARK: Reassertion (docs/SPEC.md 2.9)

    /// Checks every owned fan once. `DICT == 1` (the OS is ducking the fans) suspends all checks.
    @discardableResult
    public func reassertAll(now: TimeInterval, allowOverrideRelease: Bool = true) -> [Int: ReassertOutcome] {
        var outcomes: [Int: ReassertOutcome] = [:]
        let indices = ownedFans.filter { owned[$0]?.releasePending == false }
        guard !indices.isEmpty else { return outcomes }

        if topology.hasDICT, FanKeyReader.dictFlag(smc: smc) == true {
            if !dictSkipLogged {
                HelperLog.info("DICT is set: the OS is ducking the fans, not reasserting")
                dictSkipLogged = true
            }
            for index in indices { outcomes[index] = .skippedDICT }
            return outcomes
        }
        dictSkipLogged = false

        for index in indices {
            outcomes[index] = reassert(fan: index, now: now, allowOverrideRelease: allowOverrideRelease)
        }
        return outcomes
    }

    /// Compares mode and target with what we wrote; writes them back if the OS changed them.
    public func reassert(fan index: Int, now: TimeInterval, allowOverrideRelease: Bool = true) -> ReassertOutcome {
        guard let info = topology.fan(index), info.backend.canControl,
              var record = owned[index], !record.releasePending else { return .notOwned }
        guard let applied = record.appliedRPM else { return .ok }   // mode only, no target yet

        guard let mode = FanKeyReader.mode(smc: smc, fan: info) else {
            return .readFailed("cannot read the mode of fan \(index)")
        }
        // Raw read: a nonsense target (firmware garbage, another tool) must count as a mismatch we
        // correct, not as an unreadable key we ignore, and it must never reach an `Int(...)` conversion.
        let target: Double
        do {
            guard let tgKey = SMCKeys.fan(index, .target) else { return .readFailed("no target key for fan \(index)") }
            guard let raw = FanKeyReader.rawRPM(from: try smc.read(tgKey)) else {
                return .readFailed("fan \(index) target has no usable RPM value")
            }
            target = raw
        } catch {
            return .readFailed("\(error)")
        }

        // macOS stopped the fan at idle (mode 3). Forcing manual over it is the race behind the
        // 2026-11-27 incident (fan left manual at target 0, mode writes refused, FBAD latched), so
        // hand the fan back instead. This holds in failsafe too: a fan stuck in manual at 0 is worse
        // than one under macOS's own controller, which spins it as the machine heats. The failsafe
        // tries a fresh takeover every tick, which goes ahead once the fan has left mode 3.
        if mode == FanKeyReader.idleStopMode {
            yieldToIdleStop(info, why: allowOverrideRelease ? "reassertion" : "failsafe reassertion")
            return .yieldedToIdleStop
        }

        let modeOK = mode == 1
        let targetOK = target.isFinite && abs(target - applied) <= Self.reassertToleranceRPM
        if modeOK && targetOK {
            return .ok
        }

        // The OS (or another tool) changed our settings. Count it; too many in a row means we lose.
        record.correctionTimes = record.correctionTimes.filter { now - $0 <= Self.fightWindow } + [now]
        owned[index] = record
        let corrections = record.correctionTimes.count
        let what = "mode \(mode) (want 1), target \(FanKeyReader.rpmText(target)) (want \(FanKeyReader.rpmText(applied)))"

        if allowOverrideRelease, corrections >= Self.fightLimit {
            HelperLog.error("fan \(index): the system keeps overriding us (\(corrections) corrections in \(Int(Self.fightWindow)) s, \(what)); giving up")
            _ = release(fan: index, reason: "os_override")
            return .overrideDetected(corrections: corrections)
        }

        HelperLog.warning("fan \(index): reasserting (\(what)), correction \(corrections)")
        do {
            if !modeOK { try engage(info, attempts: retry.reassertAttempts, backoff: retry.reassertBackoff) }
            try writeTarget(info, rpm: applied)
            return .corrected(what)
        } catch {
            return .correctionFailed("\(error)")
        }
    }

    // MARK: Internals

    /// A fan whose last release did not stick must get back to auto before it can be taken again.
    /// One attempt, and only when the back-off slot has come: a client retrying its takeover must
    /// not turn into a burst of refused writes, nor block its request for seconds.
    private func finishPendingRelease(_ info: FanInfo) throws {
        guard let record = owned[info.index], record.releasePending else { return }
        if let due = record.nextRetryAt, clock() < due {
            throw FanWriterError.modeRejected(fan: info.index, detail: "previous release is still pending; next attempt in \(Int((due - clock()).rounded(.up))) s")
        }
        if case .pending(let detail) = release(fan: info.index, reason: "finishing pending release before takeover", attempts: 1) {
            throw FanWriterError.modeRejected(fan: info.index, detail: "previous release is still pending: \(detail)")
        }
    }

    private func controllableFan(_ index: Int) throws -> FanInfo {
        guard let info = topology.fan(index) else { throw FanWriterError.noSuchFan(index) }
        guard info.backend.canControl else {
            throw FanWriterError.notControllable(fan: index, reason: topology.unusableReasons[index] ?? "no backend")
        }
        return info
    }

    /// Steps 0, 2, 3 of the takeover sequence. Creates the ownership record (capturing the original
    /// values) before the first write. Releases the fan again if it was new and the mode would not stick.
    /// - Returns: true if the mode byte had to be written (a new takeover, or the OS had reverted it).
    @discardableResult
    private func engage(_ info: FanInfo, attempts: Int, backoff: TimeInterval) throws -> Bool {
        let index = info.index
        let isNew = owned[index] == nil
        lastEngageAt = clock()
        if isNew {
            // 0. Capture the originals once per ownership, before anything is written.
            var record = HardwareOwnership(fan: index)
            record.originalMode = FanKeyReader.mode(smc: smc, fan: info)
            if let tg = SMCKeys.fan(index, .target) {
                record.originalTarget = try? smc.read(tg).bytes
            }
            switch record.originalMode {
            case FanKeyReader.idleStopMode?:
                // macOS has stopped this fan at idle. Measured on an M4 Pro: writing manual mode in
                // this state races the firmware (0x82 refusals), and once it left fan 1 in manual at
                // target 0 with FBAD latched. Leave it to macOS; it spins the fan up (mode 0) as the
                // machine warms, and the next attempt then succeeds.
                throw FanWriterError.modeRejected(fan: index, detail: Self.idleStopDetail)
            case nil:
                // Unknown is not auto: it may be the idle stop we cannot see.
                throw FanWriterError.modeRejected(fan: index, detail: Self.modeUnreadableDetail)
            case 1?:
                HelperLog.warning("fan \(index) was already in manual mode before takeover (another tool?)")
            default:
                break
            }
            owned[index] = record
        } else {
            switch FanKeyReader.mode(smc: smc, fan: info) {
            case 1?:
                return false   // already ours and still manual: skip the mode write
            case FanKeyReader.idleStopMode?:
                // Ours, but macOS has since stopped it at idle: the same race as above. Hand it back.
                yieldToIdleStop(info, why: "takeover of an owned fan")
                throw FanWriterError.modeRejected(fan: index, detail: Self.idleStopDetail)
            case nil:
                throw FanWriterError.modeRejected(fan: index, detail: Self.modeUnreadableDetail)
            default:
                break
            }
        }

        // 2 and 3. Manual mode, verified, with retries (thermalmonitord may reclaim it). Every attempt
        // reads the mode right before it writes: macOS can idle-stop the fan between two attempts,
        // and a write that "failed" may have landed after all.
        var smcErrors = 0
        var wroteMode = false
        var gate: ModeGate?
        let failure = retrying(attempts, backoff: backoff) { attempt in
            switch FanKeyReader.mode(smc: self.smc, fan: info) {
            case 1? where attempt > 0:
                return nil   // the previous attempt's write landed late; nothing more to write
            case FanKeyReader.idleStopMode?:
                gate = .idleStop
                throw ModeGate.idleStop
            case nil:
                gate = .unreadable
                throw ModeGate.unreadable
            default:
                break
            }
            // Older M-series: unlock test mode first (best effort; the mode write is what decides).
            if info.hasFtst { self.setFtst(info) }
            wroteMode = true
            do { try self.writeMode(info, manual: true) } catch {
                smcErrors += 1
                throw error
            }
            let mode = FanKeyReader.mode(smc: self.smc, fan: info)
            return mode == 1 ? nil : "mode reads \(mode.map(String.init) ?? "unreadable") after writing manual"
        }
        if let failure {
            let detail: String
            switch gate {
            case .idleStop?:
                detail = Self.idleStopDetail   // logged by `yieldToIdleStop` below
            case .unreadable?:
                detail = Self.modeUnreadableDetail
                HelperLog.warning("fan \(index): mode became unreadable during the takeover; no further manual-mode write [\(snapshotText(info))]")
            case nil:
                detail = failure
                HelperLog.warning("fan \(index): manual mode not accepted after \(max(attempts, 1)) attempts (\(smcErrors) SMC errors; last: \(failure)) [\(snapshotText(info))]")
            }
            if gate == .idleStop {
                // Owned or new, a fan macOS idle-stopped is the system's again.
                yieldToIdleStop(info, why: "during a takeover")
            } else if isNew {
                _ = release(fan: index, reason: "mode_rejected")
            }
            if wroteMode, isNew || gate == .idleStop { secureLateManualMode(info) }
            throw FanWriterError.modeRejected(fan: index, detail: detail)
        }
        return true
    }

    /// Why `engage` stopped before writing manual mode. Thrown inside `retrying` as a permanent error.
    private enum ModeGate: Error {
        case idleStop
        case unreadable
    }

    /// Text of a refusal because macOS has the fan stopped at idle. The app matches on part of it
    /// ("stopped this fan at idle") to treat the refusal as a wait, not a fault.
    public static let idleStopDetail = "macOS has stopped this fan at idle (mode 3); retry once it spins"
    public static let modeUnreadableDetail = "the fan's mode cannot be read; not switching it to manual blind"

    /// Hands an owned fan that macOS has idle-stopped (mode 3) back to the system: the ownership
    /// record goes, nothing is written over mode 3 (`release` sees it as system controlled). The fan
    /// is macOS's responsibility until it leaves mode 3; a later takeover then starts afresh.
    private func yieldToIdleStop(_ info: FanInfo, why: String) {
        if emergency {
            HelperLog.critical("fan \(info.index): FAILSAFE is hot but macOS has this fan stopped at idle (mode 3); not forcing manual mode over it (\(why)). macOS's own controller is responsible for it until it spins [\(snapshotText(info))]")
        } else {
            HelperLog.warning("fan \(info.index): macOS stopped it at idle (mode 3); handing it back (\(why))")
        }
        _ = release(fan: info.index, reason: "os_idle_stop")
    }

    /// After a failed takeover: looks once more, `engageSettle` later. A mode write the SMC reported
    /// as refused can still land (measured on an M4 Pro: fan 1 ended in manual mode with target 0
    /// after its takeover had given up and released). If it did, the fan gets a safe target FIRST and
    /// is then returned to auto, so it never sits in manual mode at 0 RPM. A release that is already
    /// pending is holding a safe target and retries on its own.
    private func secureLateManualMode(_ info: FanInfo) {
        sleeper(retry.engageSettle)
        guard FanKeyReader.mode(smc: smc, fan: info) == 1, owned[info.index]?.releasePending != true else { return }
        HelperLog.critical("fan \(info.index): manual mode landed after the takeover gave up; setting a safe target, then returning it to auto [\(snapshotText(info))]")
        _ = ensureSafeTarget(info, applied: nil, why: "late manual mode after a failed takeover")
        _ = forceRelease(fan: info.index, reason: "late manual mode after a failed takeover")
    }

    private func setFtst(_ info: FanInfo) {
        ftstResetDue = nil
        do {
            try writeKey(SMCKeys.fanTest, [1], fan: info)
            ftstActive = true
        } catch {
            HelperLog.warning("could not write Ftst=1: \(error)")
        }
    }

    /// Writes the mode byte (Backend A) or flips this fan's bit in `FS! ` (Backend B).
    private func writeMode(_ info: FanInfo, manual: Bool) throws {
        switch info.backend {
        case .appleSiliconMd(let name):
            guard let key = FourCC(name) else { throw FanWriterError.forbiddenKey(SMCKeys.dict) }
            try writeKey(key, [manual ? 1 : 0], fan: info)
        case .intelForced:
            let value = try smc.read(SMCKeys.fanForceBits)
            guard let bits = SMCCodec.decodeUInt16(value.bytes) else {
                throw SMCError.invalidValue(key: SMCKeys.fanForceBits, reason: "expected two bytes")
            }
            let mask = UInt16(1) << UInt16(info.index)
            let updated = manual ? bits | mask : bits & ~mask
            if updated != bits {
                try writeKey(SMCKeys.fanForceBits, SMCCodec.encodeUInt16(updated), fan: info)
            }
        case .none:
            throw FanWriterError.notControllable(fan: info.index, reason: "no backend")
        }
    }

    /// True when the fan reads as manual with `rpm` as its target (within the readback tolerance).
    private func isHolding(_ info: FanInfo, rpm: Double) -> Bool {
        guard FanKeyReader.mode(smc: smc, fan: info) == 1,
              let key = SMCKeys.fan(info.index, .target),
              let value = try? smc.read(key),
              let now = FanKeyReader.rpm(from: value) else { return false }
        return abs(now - rpm) <= Self.readbackToleranceRPM
    }

    /// Writes the target and checks it reads back within 1 RPM (docs/SPEC.md 2.7 step 4).
    private func writeTarget(_ info: FanInfo, rpm: Double) throws {
        guard let key = SMCKeys.fan(info.index, .target) else { throw FanWriterError.noSuchFan(info.index) }
        let live: SMCKeyInfo
        do { live = try smc.keyInfo(key) } catch {
            throw FanWriterError.targetRejected(fan: info.index, detail: "\(error)")
        }
        guard live.type == .flt || live.type == .fpe2,
              let bytes = SMCCodec.encodeNumeric(rpm, type: live.type) else {
            throw FanWriterError.targetRejected(fan: info.index, detail: "cannot encode \(rpm) RPM as \(live.type)")
        }
        owned[info.index]?.targetWritten = true
        let failure = retrying(retry.targetAttempts, backoff: retry.targetBackoff) { _ in
            try self.writeKey(key, bytes, fan: info)
            guard let value = try? self.smc.read(key), let now = FanKeyReader.rpm(from: value) else {
                return "target is unreadable after writing"
            }
            return abs(now - rpm) <= Self.readbackToleranceRPM ? nil : "target reads \(now), expected \(rpm)"
        }
        if let failure { throw FanWriterError.targetRejected(fan: info.index, detail: failure) }
    }

    /// The single choke point for hardware writes: only keys this fan's backend uses are allowed.
    private func writeKey(_ key: FourCC, _ bytes: [UInt8], fan info: FanInfo) throws {
        var allowed: Set<FourCC> = []
        if let tg = SMCKeys.fan(info.index, .target) { allowed.insert(tg) }
        switch info.backend {
        case .appleSiliconMd(let name):
            if let mode = FourCC(name) { allowed.insert(mode) }
            if info.hasFtst { allowed.insert(SMCKeys.fanTest) }
        case .intelForced:
            allowed.insert(SMCKeys.fanForceBits)
        case .none:
            break
        }
        guard allowed.contains(key) else { throw FanWriterError.forbiddenKey(key) }
        try smc.write(key, bytes: bytes)
    }

    /// Runs `body` up to `attempts` times, sleeping `backoff` between tries. `body` returns nil on
    /// success or a description of what went wrong. Permanent errors (wrong size, not writable,
    /// read-only connection) are not retried. Returns nil on success, else the last failure.
    private func retrying(_ attempts: Int, backoff: TimeInterval, _ body: (Int) throws -> String?) -> String? {
        var failure = "no attempt was made"
        for attempt in 0..<max(attempts, 1) {
            if attempt > 0 { sleeper(backoff) }
            do {
                guard let problem = try body(attempt) else { return nil }
                failure = problem
            } catch {
                failure = "\(error)"
                if Self.isPermanent(error) { return failure }
            }
        }
        return failure
    }

    private static func isPermanent(_ error: Error) -> Bool {
        if error is ModeGate { return true }
        switch error as? SMCError {
        case .sizeMismatch, .notWritable, .writeNotPermitted, .keyNotFound, .payloadTooLarge, .closed: return true
        default: return false
        }
    }
}
