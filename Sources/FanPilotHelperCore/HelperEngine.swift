import FanPilotKit
import Foundation
import IOKit.ps

/// The helper's brain: protocol handling, per-connection ownership, leases, the 1 Hz maintenance
/// tick, the thermal failsafe and the release-on-everything rules (docs/SPEC.md 4.4 and 4.5).
///
/// The engine owns no sockets and no timers. The server feeds it requests and calls `tick()` at
/// `desiredTickInterval`; tests drive it with a manual clock and a mock SMC, no root needed.
///
/// NOT thread-safe: every call must come from one serial queue.
public final class HelperEngine {
    /// Result of handling one request.
    public struct Outcome: Sendable {
        public var reply: WireReply
        /// The server should close the connection after sending the reply.
        public var closeConnection: Bool
    }

    /// Public view of who holds a fan, for tests and diagnostics.
    public struct HoldInfo: Equatable, Sendable {
        public var fan: Int
        public var owner: Int?
        public var clientRPM: Double?
        public var leaseExpiry: TimeInterval?
        /// True while the helper itself keeps the fan at maximum because its client went away while
        /// the machine was warm (docs/SPEC.md 4.5 #14).
        public var guardHold: Bool
    }

    /// Seconds between samples while clients are connected but no fan is held.
    public static let idleTickSeconds: TimeInterval = 5
    public static let activeTickSeconds: TimeInterval = 1
    /// After the OS beat us on a fan, new takeovers of that fan are refused for this long.
    public static let overrideCooldownSeconds: TimeInterval = 60

    /// The SMC is unreliable for a few seconds after wake (docs/SPEC.md 3.5 / 4.6), so fan discovery
    /// is repeated this long after `HasPoweredOn` instead of immediately.
    public static let wakeRediscoveryDelaySeconds: TimeInterval = 5
    private static let maxRediscoveryAttempts = 3

    private struct Hold {
        /// Connection id of the client that controls the fan; nil if only the failsafe holds it.
        var owner: Int?
        /// The client's last accepted (clamped) target. Not restored when the failsafe clears (the
        /// fan stays at maximum until the client sends a fresh one), so it is dropped then.
        var clientRPM: Double?
        var leaseExpiry: TimeInterval?
        var since: TimeInterval
        /// Non-nil marks a guard hold: the client is gone, the helper keeps the fan at maximum while warm.
        var guardSince: TimeInterval?
        /// A parked guard hold: the client is gone while the Mac is cool and on its adapter, so the fan
        /// is kept at minimum (instead of being released into macOS's idle stop, which the next
        /// controller cannot take over). It escalates to maximum if the hot set reaches the guard line.
        var parked = false
    }

    /// True on the power adapter. Parking (see `Hold.parked`) only happens on the adapter.
    public var onACPower: () -> Bool = HelperEngine.systemOnACPower

    public static func systemOnACPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPSACPowerValue
    }

    private struct ConnectionState {
        var helloDone = false
        var client = ""
    }

    private struct HandlerError: Error {
        var code: WireErrorCode
        var message: String
        var forcedRPM: Double?

        init(_ code: WireErrorCode, _ message: String, forcedRPM: Double? = nil) {
            self.code = code
            self.message = message
            self.forcedRPM = forcedRPM
        }
    }

    public let config: HelperConfig
    public private(set) var topology = FanTopology()
    public private(set) var lastError: String?

    private let smc: SMCClient
    private let hotSet: HotSetProvider
    private let writer: FanWriter
    private let clock: () -> TimeInterval
    /// Hardware model used for fan display names; nil keeps the generic "Fan N" (tests).
    private let modelIdentifier: String?

    private var holds: [Int: Hold] = [:]
    private var connections: [Int: ConnectionState] = [:]
    private var shadow: ShadowFailsafe?
    private var failsafe: FailsafeMonitor
    private var lastHotReading: HotSetReading?
    private var lastHotSampleAt: TimeInterval?
    private var cooldownUntil: [Int: TimeInterval] = [:]
    private var shuttingDown = false
    private var rediscoveryDue: TimeInterval?
    private var rediscoveryAttempts = 0
    private var lastHoldSummaryAt: TimeInterval?
    /// When the hot set first dropped below `guardReleaseBelowC` (nil: warm, or no guard hold).
    private var guardCoolSince: TimeInterval?
    /// Fans the hot failsafe left to macOS because they read mode 3 (logged once per episode).
    private var failsafeIdleStopped: Set<Int> = []

    /// - Parameters:
    ///   - failsafeTestC: lowers the failsafe trigger below the usual 85 C floor (never above the
    ///     configured value) to test the failsafe on real hardware. Nil in normal operation.
    ///   - clock: monotonic seconds; defaults to the system uptime.
    ///   - sleep: used by the writer's retry back-off; tests pass a no-op.
    public init(smc: SMCClient,
                hotSet: HotSetProvider,
                config: HelperConfig,
                retry: RetryPolicy = .standard,
                failsafeTestC: Double? = nil,
                model: String? = nil,
                clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        let config = config.normalized()
        self.smc = smc
        self.hotSet = hotSet
        self.config = config
        self.clock = clock
        self.modelIdentifier = model
        if let test = failsafeTestC, test.isFinite, test >= 40, test < config.failsafeTempC {
            self.failsafe = FailsafeMonitor(triggerC: test, floorC: 40)
            HelperLog.warning("FAILSAFE TEST MODE: the failsafe trips at \(Int(test)) C instead of \(Int(config.failsafeTempC)) C")
        } else {
            self.failsafe = FailsafeMonitor(triggerC: config.failsafeTempC)
        }
        self.writer = FanWriter(smc: smc, topology: FanTopology(), retry: retry, sleep: sleep, clock: clock)
    }

    // MARK: - Lifecycle

    /// Discovers fans and sensors, then returns every fan to auto: whatever a previous run (or a
    /// crash) left behind is undone before the first client can connect (docs/SPEC.md 4.5 #4).
    public func start() {
        if modelIdentifier == "Mac16,8" { shadow = ShadowFailsafe(triggerC: failsafe.triggerC) }
        topology = FanTopology.discover(smc: smc, model: modelIdentifier)
        writer.updateTopology(topology)
        // Release FIRST. Everything after this (sensor enumeration walks thousands of SMC keys and
        // opens HID services) may stall or crash, and a launchd restart loop must still free the fans.
        let touched = writer.releaseStaleState(reason: "startup")
        if !touched.isEmpty { HelperLog.warning("startup: returned fans \(touched) to auto") }

        if topology.isMonitorOnly {
            HelperLog.warning("monitor only: \(topology.monitorReason ?? "no controllable fan")")
        }
        for fan in topology.fans {
            HelperLog.info("fan \(fan.index): \(fan.backend.kind) \(fan.modeKey ?? "-") limits \(Int(fan.minRPM))...\(Int(fan.maxRPM)) RPM\(fan.hasFtst ? " Ftst" : "")")
        }
        hotSet.refresh()
    }

    /// Releases everything and refuses all further control. Called on SIGTERM and friends.
    public func shutdown(reason: String) {
        shuttingDown = true
        releaseEverything(reason: reason)
        writer.resetFtstIfDue(now: clock(), force: true)
    }

    public var isShuttingDown: Bool { shuttingDown }

    /// `kIOMessageSystemWillSleep`: fans go back to auto before the machine sleeps (SPEC 4.5 #5),
    /// except on the adapter: a fan held in manual mode is parked at its minimum instead (see
    /// `Hold.parked`). Released, macOS idle-stops it during the sleep and it is still in mode 3 at
    /// wake, where no controller may take it over: the chip then reaches ~95 C under the next load
    /// before macOS spins the fan. A client that wants its fans back in system control for the sleep
    /// says so with `auto` (the app does, unless it holds the fans on the adapter).
    public func systemWillSleep() {
        HelperLog.info("system will sleep")
        let now = clock()
        var parked: Set<Int> = []
        if config.guardEnabled, failsafe.state == .normal, onACPower() {
            for fan in holds.keys.sorted() {
                guard let hold = holds[fan], writer.isOwned(fan), writer.ownership(of: fan)?.releasePending != true,
                      let info = topology.fan(fan), info.backend.canControl, isManual(info) else { continue }
                if park(fan: fan, info: info, since: hold.since, now: now, reason: "system sleep") { parked.insert(fan) }
            }
        }
        for fan in Array(holds.keys) where !parked.contains(fan) { holds[fan] = nil }
        for fan in writer.ownedFans where !parked.contains(fan) { writer.release(fan: fan, reason: "system sleep") }
        writer.resetFtstIfDue(now: now, force: true)   // not while a fan is parked (it needs the unlock)
        resetShadow()
        failsafe.reset()
        writer.emergency = false
        guardCoolSince = nil
        batterySince = nil
    }

    /// `kIOMessageSystemHasPoweredOn`: undo anything the firmware left in manual mode right away
    /// (a mode-byte read plus, only if needed, a write of 0), and schedule the fan re-discovery a few
    /// seconds later. The client re-takes control itself. A fan parked for the sleep stays parked if
    /// it is still in manual mode; if the firmware changed its mode meanwhile it is let go without a
    /// mode write (the SMC is unreliable right after wake: no manual-mode write now).
    public func systemDidWake() {
        HelperLog.info("system did wake")
        resetShadow()
        failsafe.reset()
        writer.emergency = false
        lastHotReading = nil
        lastHotSampleAt = nil
        for fan in holds.keys.sorted() {
            guard let info = topology.fan(fan), writer.isOwned(fan), isManual(info) else {
                holds[fan] = nil
                if writer.isOwned(fan) {
                    HelperLog.warning("wake: parked fan \(fan) is no longer in manual mode; leaving it to the system")
                    writer.release(fan: fan, reason: "wake: no longer in manual mode")
                }
                continue
            }
            HelperLog.info("wake: fan \(fan) is still parked at minimum")
        }
        let touched = writer.releaseStaleState(reason: "wake", keeping: Set(holds.keys))
        if !touched.isEmpty { HelperLog.warning("wake: returned fans \(touched) to auto") }
        hotSet.refresh()
        rediscoveryAttempts = 0
        rediscoveryDue = clock() + Self.wakeRediscoveryDelaySeconds
    }

    /// Re-runs fan discovery after wake. A fan that was controllable before and looks unusable now is
    /// kept as it was: the hardware did not change during sleep, so a failed read is far more likely
    /// than a broken fan, and replacing the topology would silently end manual control until the next
    /// sleep or restart. After a few retries the fresh result is accepted (a fan that stays broken).
    private func rediscoverAfterWake(now: TimeInterval) {
        let fresh = FanTopology.discover(smc: smc, model: modelIdentifier)
        var accepted = fresh
        var regressed: [Int] = []
        if rediscoveryAttempts < Self.maxRediscoveryAttempts {
            for old in topology.fans where old.backend.canControl {
                if fresh.fan(old.index)?.backend.canControl != true { regressed.append(old.index) }
            }
            if !regressed.isEmpty { accepted = Self.keeping(regressed, from: topology, in: fresh) }
        }
        topology = accepted
        writer.updateTopology(accepted)

        if regressed.isEmpty || rediscoveryAttempts >= Self.maxRediscoveryAttempts {
            if rediscoveryAttempts >= Self.maxRediscoveryAttempts, fresh != accepted || fresh.isMonitorOnly {
                HelperLog.warning("wake: fan discovery still disagrees with the earlier result; using the new one")
            }
            rediscoveryDue = nil
        } else {
            rediscoveryAttempts += 1
            HelperLog.warning("wake: fans \(regressed) looked unusable after wake; keeping them and retrying discovery (\(rediscoveryAttempts)/\(Self.maxRediscoveryAttempts))")
            rediscoveryDue = now + Self.wakeRediscoveryDelaySeconds * Double(rediscoveryAttempts)
        }
    }

    private static func keeping(_ indices: [Int], from old: FanTopology, in fresh: FanTopology) -> FanTopology {
        var merged = fresh
        for index in indices {
            guard let fan = old.fan(index) else { continue }
            if let position = merged.fans.firstIndex(where: { $0.index == index }) {
                merged.fans[position] = fan
            } else {
                merged.fans.append(fan)
            }
            merged.unusableReasons[index] = nil
        }
        merged.fans.sort { $0.index < $1.index }
        merged.hasFtst = old.hasFtst || fresh.hasFtst
        merged.hasDICT = old.hasDICT || fresh.hasDICT
        merged.reportedFanCount = max(old.reportedFanCount, fresh.reportedFanCount)
        merged.discoveryNote = nil
        return merged
    }

    // MARK: - Introspection

    public var connectionCount: Int { connections.count }
    public var failsafeStatus: FailsafeStatus { statusWithSensor() }
    public var fanWriter: FanWriter { writer }

    public var holdList: [HoldInfo] {
        holds.keys.sorted().map { fan in
            let hold = holds[fan]!
            return HoldInfo(fan: fan, owner: hold.owner, clientRPM: hold.clientRPM, leaseExpiry: hold.leaseExpiry,
                           guardHold: hold.guardSince != nil)
        }
    }

    /// How often `tick()` should run: nil means no timer at all (idle).
    public var desiredTickInterval: TimeInterval? {
        if shuttingDown { return nil }
        // A pending hot sample is confirmed (or refuted) at the fast rate, even with no fan held.
        // The writer's watchdog keeps the fast rate after any takeover attempt and while a release is
        // pending or a fault is open, with or without clients (`FanWriter.needsFrequentChecks`).
        if !holds.isEmpty || failsafe.isHot || failsafe.isConfirming
            || writer.needsFrequentChecks(now: clock()) || rediscoveryDue != nil {
            return Self.activeTickSeconds
        }
        return connections.isEmpty ? nil : Self.idleTickSeconds
    }

    // MARK: - Connections

    public func connectionOpened(_ id: Int) {
        connections[id] = ConnectionState()
    }

    /// The socket closed (EOF or error): everything this connection controlled goes back to auto.
    public func connectionClosed(_ id: Int) {
        connections[id] = nil
        releaseHolds(ownedBy: id, reason: "client disconnected", involuntary: true)
        // With nobody left to protect or to answer, a half-confirmed hot sample is just history: the
        // next client's first sample must not be paired with it, however long the pause.
        if connections.isEmpty, holds.isEmpty { failsafe.forgetPendingConfirmation() }
    }

    // MARK: - Requests

    public func handle(_ request: WireRequest, from connection: Int) -> Outcome {
        let op = request.command.op
        func fail(_ error: HandlerError, close: Bool = false) -> Outcome {
            Outcome(reply: .failure(id: request.id, op: op, code: error.code, message: error.message,
                                    forcedRPM: error.forcedRPM),
                    closeConnection: close)
        }

        guard var state = connections[connection] else {
            return fail(HandlerError(.badRequest, "unknown connection"), close: true)
        }

        if case .hello(let proto, let client) = request.command {
            guard proto == Constants.protocolVersion else {
                return fail(HandlerError(.badRequest,
                                         "unsupported protocol version \(proto); this helper speaks \(Constants.protocolVersion)"),
                            close: true)
            }
            state.helloDone = true
            state.client = client
            connections[connection] = state
            HelperLog.debug("connection \(connection) hello from \"\(client)\"")
            return Outcome(reply: .success(id: request.id, body: .hello(helloReply())), closeConnection: false)
        }
        guard state.helloDone else {
            return fail(HandlerError(.badRequest, "hello must be the first message"), close: true)
        }

        do {
            try request.validate()
            let body = try perform(request.command, from: connection)
            var reply = WireReply.success(id: request.id, body: body.body)
            reply.msg = body.note
            return Outcome(reply: reply, closeConnection: body.close)
        } catch let error as HandlerError {
            return fail(error)
        } catch let error as FanWriterError {
            recordError("\(op.rawValue): \(error)")
            return fail(HandlerError(error.wireCode, error.description))
        } catch let error as WireError {
            return fail(HandlerError(.badRequest, error.description))
        } catch {
            recordError("\(op.rawValue): \(error)")
            return fail(HandlerError(.ioError, "\(error)"))
        }
    }

    private struct Performed {
        var body: WireReplyBody
        var note: String?
        var close = false
    }

    private func perform(_ command: WireCommand, from connection: Int) throws -> Performed {
        let now = clock()
        switch command {
        case .hello:
            return Performed(body: .hello(helloReply()))   // handled earlier; unreachable in practice

        case .status:
            return Performed(body: .status(statusReply(now: now)))

        case .set(let fan, let rpm, let ttl):
            let result = try applySet(fan: fan, rpm: rpm, ttl: ttl, connection: connection, now: now)
            return Performed(body: .set(result))

        case .setAll(let rpms, let ttl):
            return Performed(body: .setAll(try applySetAll(rpms, ttl: ttl, connection: connection, now: now)))

        case .auto(let selector):
            return try applyAuto(selector, now: now)

        case .heartbeat(let ttl):
            let expiry = now + effectiveTTL(ttl)
            var owned: [Int] = []
            for fan in holds.keys.sorted() where holds[fan]?.owner == connection {
                holds[fan]?.leaseExpiry = expiry
                owned.append(fan)
            }
            return Performed(body: .heartbeat(owned: owned))

        case .bye:
            releaseHolds(ownedBy: connection, reason: "client said bye", involuntary: false)
            return Performed(body: .bye, close: true)
        }
    }

    // MARK: set / setAll / auto

    private func effectiveTTL(_ requested: Double?) -> TimeInterval {
        min(requested ?? Constants.defaultLeaseSeconds, config.leaseMaxSeconds)
    }

    private func requireControllable(_ fan: Int) throws -> FanInfo {
        guard let info = topology.fan(fan) else {
            throw HandlerError(.noSuchFan, "this Mac has no fan \(fan)")
        }
        guard info.backend.canControl else {
            throw HandlerError(.monitorOnly, "fan \(fan) cannot be controlled: \(topology.unusableReasons[fan] ?? "no backend")")
        }
        return info
    }

    /// Everything that can forbid new control, checked before any hardware is touched.
    /// - Parameter sample: take a fresh hot-set sample when this would start a control session.
    ///   `setAll` passes true once per request: its later gates would only re-read the same instant.
    private func gateControl(for info: FanInfo, now: TimeInterval, sample: Bool = true) throws {
        if shuttingDown { throw HandlerError(.ioError, "the helper is shutting down") }
        if let until = cooldownUntil[info.index], now < until {
            throw HandlerError(.modeRejected,
                               "os_override: the system keeps reverting fan \(info.index); try again in \(Int(until - now)) s")
        }
        if holds.isEmpty {
            // First fan of a new control session: look at the hot set before touching anything, so we
            // never start holding fans blind or while the machine is already past the failsafe.
            if sample { sampleHotSet(now: now) }
            if lastHotReading?.maxTempC == nil, !failsafe.isHot {
                throw HandlerError(.failsafeActive, "refusing to control fans: no hot-set temperature is readable")
            }
        }
        switch failsafe.state {
        case .hot:
            throw HandlerError(.failsafeActive,
                               "thermal failsafe active at \(String(format: "%.1f", failsafe.lastTempC ?? 0)) C; fans are forced to maximum",
                               forcedRPM: info.maxRPM)
        case .blind:
            throw HandlerError(.failsafeActive, "refusing to control fans: no hot-set temperature is readable")
        case .normal:
            break
        }
    }

    /// - Parameter gated: the caller already ran `gateControl` for this request (`setAll`).
    private func applySet(fan: Int, rpm: Double, ttl: Double?, connection: Int, now: TimeInterval,
                          gated: Bool = false) throws -> SetReply {
        let info = try requireControllable(fan)
        if !gated { try gateControl(for: info, now: now) }

        let write: FanWrite
        do {
            write = try writer.takeover(fan: fan, rpm: rpm)
        } catch {
            // The writer may have handed the fan back (macOS idle-stopped it): a hold without
            // ownership would make the next heartbeat claim a fan nobody holds.
            if !writer.isOwned(fan) { holds[fan] = nil }
            throw error
        }
        let previous = holds[fan]
        if let previous, let oldOwner = previous.owner, oldOwner != connection {
            HelperLog.info("fan \(fan): control moves from connection \(oldOwner) to \(connection)")
        }
        if previous?.guardSince != nil {
            HelperLog.info("fan \(fan): connection \(connection) takes over from the guard")
        }
        holds[fan] = Hold(owner: connection,
                          clientRPM: write.applied,
                          leaseExpiry: now + effectiveTTL(ttl),
                          since: previous?.since ?? now,
                          guardSince: nil)
        return SetReply(applied: write.applied, clamped: write.clamped)
    }

    private func applySetAll(_ rpms: [Double?], ttl: Double?, connection: Int, now: TimeInterval) throws -> [SetReply?] {
        // Check every entry before touching hardware so the common mistakes are all-or-nothing.
        var sampled = false
        for (fan, rpm) in rpms.enumerated() where rpm != nil {
            let info = try requireControllable(fan)
            try gateControl(for: info, now: now, sample: !sampled)
            sampled = true
        }
        var results: [SetReply?] = []
        for (fan, rpm) in rpms.enumerated() {
            guard let rpm else {
                results.append(nil)
                continue
            }
            do {
                results.append(try applySet(fan: fan, rpm: rpm, ttl: ttl, connection: connection, now: now, gated: true))
            } catch let error as HandlerError {
                throw HandlerError(error.code, "fan \(fan): \(error.message) (earlier fans in this request stay applied)",
                                   forcedRPM: error.forcedRPM)
            } catch let error as FanWriterError {
                throw HandlerError(error.wireCode, "fan \(fan): \(error) (earlier fans in this request stay applied)")
            }
        }
        return results
    }

    private func applyAuto(_ selector: FanSelector, now: TimeInterval) throws -> Performed {
        let fans: [Int]
        switch selector {
        case .all:
            // Recovery must not depend on discovery's verdict: include fans that only have a mode key.
            fans = writer.recoveryIndices()
        case .fan(let fan):
            if !writer.canRecover(fan: fan) { _ = try requireControllable(fan) }
            fans = [fan]
        }

        var released: [Int] = []
        var stuck: [String] = []
        var heldByFailsafe = false
        for fan in fans {
            if failsafe.isHot, let hold = holds[fan] {
                // The client lets go, but the failsafe keeps the fan at maximum until it clears.
                if hold.owner != nil { released.append(fan) }
                holds[fan]?.owner = nil
                holds[fan]?.clientRPM = nil
                holds[fan]?.leaseExpiry = nil
                holds[fan]?.guardSince = nil      // an explicit release; the failsafe alone holds it now
                heldByFailsafe = true
                continue
            }
            holds[fan] = nil
            // `auto` is also the recovery command: a fan we have no record of but whose mode is not
            // auto (left over from a crash, or set by hand) is returned to auto too.
            let outcome = writer.isOwned(fan)
                ? writer.release(fan: fan, reason: "auto requested")
                : writer.forceRelease(fan: fan, reason: "auto requested (recovery)")
            switch outcome {
            case .released?: released.append(fan)
            case .pending(let detail)?: stuck.append("fan \(fan): \(detail)")
            case .notOwned?, nil: break
            }
        }
        if !stuck.isEmpty {
            let message = "could not return to auto, retrying every second: " + stuck.joined(separator: "; ")
            recordError(message)
            throw HandlerError(.ioError, message)
        }
        let note = heldByFailsafe ? "thermal failsafe is active: fans stay at maximum until the temperature drops" : nil
        return Performed(body: .auto(released: released), note: note)
    }

    // MARK: Replies

    private func helloReply() -> HelloReply {
        HelloReply(fans: topology.fans,
                   failsafeTempC: failsafe.triggerC,
                   leaseMaxS: config.leaseMaxSeconds,
                   monitorOnly: topology.isMonitorOnly,
                   monitorReason: topology.monitorReason,
                   build: BuildStamp.commit)
    }

    private func statusReply(now: TimeInterval) -> StatusReply {
        var fans: [FanStatus] = []
        for info in topology.fans {
            let hold = holds[info.index]
            let pending = writer.ownership(of: info.index)?.releasePending == true
            // A pending fan has no lease and no client; "held, lease 0 s" would hide that it is stuck.
            let remain = pending ? 0 : max(0, (hold?.leaseExpiry ?? now) - now)
            let owned = writer.isOwned(info.index)
            var status: FanStatus
            do {
                let reading = try FanKeyReader.reading(smc: smc, fan: info)
                status = FanStatus(reading: reading, owned: owned, leaseRemainS: remain)
            } catch {
                recordError("status: fan \(info.index): \(error)")
                status = FanStatus(index: info.index, actualRPM: 0, targetRPM: 0, mode: 0,
                                   minRPM: info.minRPM, maxRPM: info.maxRPM, owned: owned, leaseRemainS: remain)
            }
            status.releasePending = pending
            status.fault = writer.fault(of: info.index)?.rawValue
            status.fbad = writer.fbadFlag(fan: info.index)
            status.guardHold = hold?.guardSince != nil ? true : nil
            status.parked = hold?.guardSince != nil && hold?.parked == true ? true : nil
            fans.append(status)
        }
        var dict: Int?
        if topology.hasDICT, let flag = FanKeyReader.dictFlag(smc: smc) { dict = flag ? 1 : 0 }
        return StatusReply(fans: fans, failsafe: statusWithSensor(), lastError: lastError, dict: dict, shadow: shadow?.status(legacyActive: failsafe.isActive))
    }

    // MARK: - Maintenance tick

    /// The 1 Hz (or 5 s) maintenance pass: failsafe, leases, reassertion, pending releases.
    public func tick() {
        guard !shuttingDown else { return }
        let now = clock()

        if let due = rediscoveryDue, now >= due { rediscoverAfterWake(now: now) }

        // 1. Failsafe first: it overrides everything else.
        let sampleDue = lastHotSampleAt.map { now - $0 >= Self.idleTickSeconds - 0.5 } ?? true
        // A fan whose release is pending sits in manual mode at our safety target: the failsafe must
        // watch over it every second, client or not, so that it can be forced to maximum.
        let stuck = !writer.pendingReleases.isEmpty
        let watching = !holds.isEmpty || stuck || failsafe.isHot || failsafe.isConfirming || (!connections.isEmpty && sampleDue)
        if watching { sampleHotSet(now: now) }
        if failsafe.isHot { forceMissingFansToMaximum(now: now) }

        // 2. Leases: a client that stopped talking loses its fans.
        for fan in holds.keys.sorted() {
            guard let hold = holds[fan], let expiry = hold.leaseExpiry, now >= expiry else { continue }
            if failsafe.isHot {
                HelperLog.info("fan \(fan): client lease expired during failsafe; failsafe keeps the fan")
            }
            guardOrRelease(fan: fan, now: now, reason: "lease expired")
        }

        // 2b. Guard holds: keep them while the machine is warm, release them once it has cooled.
        guardStep(now: now)

        // 3. Reassertion with anti-fight. In failsafe the point is to hold maximum, so never give up.
        let outcomes = writer.reassertAll(now: now, allowOverrideRelease: !failsafe.isHot)
        for (fan, outcome) in outcomes.sorted(by: { $0.key < $1.key }) {
            switch outcome {
            case .overrideDetected(let corrections):
                holds[fan] = nil
                cooldownUntil[fan] = now + Self.overrideCooldownSeconds
                recordError("os_override: the system reverted fan \(fan) \(corrections) times in \(Int(FanWriter.fightWindow)) s; released to auto")
            case .yieldedToIdleStop:
                // Also in failsafe (the writer logged it loudly then); `forceMissingFansToMaximum`
                // takes the fan over again once it has left mode 3.
                holds[fan] = nil
                cooldownUntil[fan] = now + Self.overrideCooldownSeconds
                if failsafe.isHot { failsafeIdleStopped.insert(fan) }
            case .correctionFailed(let detail), .readFailed(let detail):
                recordError("fan \(fan): \(detail)")
            case .ok, .notOwned, .skippedDICT, .corrected:
                break
            }
        }

        // 4. Releases that did not stick are retried until they do, on a back-off.
        writer.retryPendingReleases(now: now)

        // 5. The watchdog: every fan with a mode key, owned or not (`FanWriter.sweep`).
        let held = Set(holds.keys)
        for (fan, fault) in writer.sweep(now: now, held: held).sorted(by: { $0.key < $1.key }) {
            recordError("fan \(fan): watchdog: \(fault.rawValue)")
        }
        writer.resetFtstIfDue(now: now)

        // A hold without hardware ownership is a lie; drop it so heartbeats tell the truth.
        for fan in Array(holds.keys) where !writer.isOwned(fan) { holds[fan] = nil }

        logHoldSummaryIfDue(now: now)
    }

    /// Small target changes are logged at debug level only (`FanWriter.logStepFraction`), so while
    /// fans are held one line a minute records where they actually are.
    public static let holdSummarySeconds: TimeInterval = 60

    private func logHoldSummaryIfDue(now: TimeInterval) {
        guard !holds.isEmpty else {
            lastHoldSummaryAt = nil
            return
        }
        guard let last = lastHoldSummaryAt else {
            lastHoldSummaryAt = now      // the takeover itself was just logged
            return
        }
        guard now - last >= Self.holdSummarySeconds else { return }
        lastHoldSummaryAt = now
        let parts = holds.keys.sorted().map { fan -> String in
            let rpm = writer.ownership(of: fan)?.appliedRPM.map { "\(Int($0)) RPM" } ?? "no target"
            let who = holds[fan]?.owner.map { "connection \($0)" } ?? (holds[fan]?.guardSince != nil ? "guard" : "failsafe")
            return "fan \(fan) \(rpm) (\(who))"
        }
        HelperLog.info("holding: " + parts.joined(separator: ", "))
    }

    // MARK: - Failsafe plumbing

    /// Name of the sensor that tripped the current hot failsafe, for the status reply.
    private var tripSensor: String?

    private func statusWithSensor() -> FailsafeStatus {
        var status = failsafe.status
        if status.reason == "hot_sensor" { status.sensor = tripSensor }
        return status
    }

    /// `Tp04 (raw 90.0 C)` becomes `Tp04`.
    static func shortSensorName(_ name: String?) -> String? {
        guard let name else { return nil }
        let short = name.components(separatedBy: " (raw").first ?? name
        return short.isEmpty ? nil : short
    }

    private func resetShadow() {
        if failsafe.isActive, let reading = lastHotReading {
            logShadow(rule: "legacy", event: "exit-reset", reading: reading)
        }
        if shadow?.active == true, let reading = lastHotReading {
            logShadow(rule: "shadow", event: "exit-reset", reading: reading)
        }
        if modelIdentifier == "Mac16,8" { shadow = ShadowFailsafe(triggerC: failsafe.triggerC) }
    }

    /// Stable machine-readable payload in the existing INFO log; no new log file or fan reads.
    private func logShadow(rule: String, event: String, reading: HotSetReading) {
        guard let shadow else { return }
        let legacyKey = Self.shortSensorName(reading.hottest)?.replacingOccurrences(of: "smc:", with: "")
        let legacySample = reading.shadowSamples.filter { $0.key == legacyKey }.max { $0.value < $1.value }
        let winner = rule == "legacy" ? legacySample : shadow.winner
        let key = rule == "legacy" ? (legacyKey ?? tripSensor) : winner?.key
        let fields: [String: Any] = [
            "rule": rule, "event": event,
            "branch": rule == "legacy" ? (shadow.raw?.key == legacyKey ? "raw-immediate" : "ordinary") : (shadow.branch ?? "ordinary"),
            "key": key ?? NSNull(), "value": winner?.value as Any? ?? NSNull(),
            "ordinaryMax": shadow.ordinary?.value as Any? ?? NSNull(), "ordinaryKey": shadow.ordinary?.key as Any? ?? NSNull(),
            "rawMax": shadow.raw?.value as Any? ?? NSNull(), "rawKey": shadow.raw?.key as Any? ?? NSNull(),
            "ordinarySampledAt": shadow.ordinary?.sampledAt as Any? ?? NSNull(),
            "rawSampledAt": shadow.raw?.sampledAt as Any? ?? NSNull(), "dwell": shadow.dwell,
            "referenceAge": shadow.referenceAge as Any? ?? NSNull(),
            "sampledAt": winner?.sampledAt as Any? ?? NSNull(),
            "legacyActive": rule == "legacy" && event == "exit-reset" ? false : failsafe.isActive,
            "active": rule == "shadow" && event.hasPrefix("exit") ? false : shadow.active,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
           let line = String(data: data, encoding: .utf8) { HelperLog.info("SHADOW " + line) }
    }

    private func sampleHotSet(now: TimeInterval) {
        let reading = hotSet.read()
        lastHotReading = reading
        lastHotSampleAt = now
        let legacyWasActive = failsafe.isHot
        let transition = failsafe.update(now: now, hotMax: reading.maxTempC,
                                         controlling: !holds.isEmpty || !writer.pendingReleases.isEmpty)
        if shadow != nil {
            let event = shadow?.update(now: clock(), samples: reading.shadowSamples,
                                       controlling: !holds.isEmpty || !writer.pendingReleases.isEmpty)
            if let event { logShadow(rule: "shadow", event: event, reading: reading) }
            if legacyWasActive != failsafe.isHot {
                logShadow(rule: "legacy", event: failsafe.isHot ? "entry" : (failsafe.isBlind ? "exit-blind" : "exit"), reading: reading)
            }
        }
        writer.emergency = failsafe.isHot
        if !failsafe.isHot { failsafeIdleStopped.removeAll() }
        guard let transition else { return }

        switch transition {
        case .enteredHot(let temp):
            tripSensor = Self.shortSensorName(reading.hottest)
            HelperLog.critical("FAILSAFE: \(reading.hottest ?? "hot set") effective policy value \(String(format: "%.1f", temp)) C >= \(Int(failsafe.triggerC)) C, forcing all fans to maximum")
            recordError("failsafe: \(String(format: "%.1f", temp)) C, fans forced to maximum")
            forceMissingFansToMaximum(now: now)
        case .cleared:
            HelperLog.warning("failsafe cleared (hot set below \(Int(failsafe.clearBelowC)) C for \(Int(FailsafeMonitor.clearHoldSeconds)) s); client-held fans stay at maximum until their client sends a new target")
            restoreAfterFailsafe(now: now)
        case .enteredBlind:
            HelperLog.error("no hot-set temperature readable for \(Int(FailsafeMonitor.blindSeconds)) s: returning all fans to auto")
            recordError("blind: no hot-set temperature readable, fans returned to auto")
            releaseEverything(reason: "blind (no temperature readable)")
        case .recoveredFromBlind:
            HelperLog.info("hot-set temperature readable again")
        }
    }

    /// Makes sure every controllable fan is held at its live maximum.
    ///
    /// A fan whose release is pending cannot be taken over (its mode key refuses writes), and trying
    /// every tick only produced a release-retry storm. Measured on an M4 Pro: at 100 C the failsafe
    /// forced fan 0 to maximum while fan 1 sat in manual mode at target 0 and 0 RPM. Such a fan gets
    /// its maximum target written directly instead (`FanWriter.holdStuckFan` with `emergency` set);
    /// its release keeps retrying on its own back-off.
    private func forceMissingFansToMaximum(now: TimeInterval) {
        guard !shuttingDown else { return }
        let stuck = Set(writer.pendingReleases)
        for fan in stuck.sorted() { writer.holdStuckFan(fan) }
        for info in topology.controllableFans where !stuck.contains(info.index) {
            if isHeldAtMaximum(info) { continue }
            do {
                try writer.takeover(fan: info.index, rpm: info.maxRPM)
                failsafeIdleStopped.remove(info.index)
                if holds[info.index] == nil {
                    holds[info.index] = Hold(owner: nil, clientRPM: nil, leaseExpiry: nil, since: now)
                }
            } catch let error as FanWriterError where error.isIdleStop {
                // macOS has this fan stopped at idle: never forced to manual, not even now. The writer
                // wrote nothing (and released it if it was ours); every tick tries again, and the
                // takeover goes ahead once macOS spins the fan. Said loudly once per episode.
                holds[info.index] = nil
                if failsafeIdleStopped.insert(info.index).inserted {
                    HelperLog.critical("FAILSAFE: fan \(info.index) is stopped at idle by macOS (mode 3); not forcing manual mode over it. macOS's controller is responsible for it; retrying once it leaves mode 3")
                    recordError("failsafe: fan \(info.index) idle-stopped by macOS (mode 3), left to macOS")
                }
            } catch {
                recordError("failsafe could not force fan \(info.index) to maximum: \(error)")
                // Keeping a client's stale, possibly low, manual target while the machine is past the
                // failsafe temperature is the one outcome this code must not allow. The OS fan curve
                // is the better fallback; the next tick tries for maximum again.
                holds[info.index] = nil
                if writer.ownership(of: info.index)?.releasePending == true {
                    writer.holdStuckFan(info.index)   // already retrying; one more release would only block
                } else if writer.isOwned(info.index) {
                    writer.release(fan: info.index, reason: "failsafe could not reach maximum: \(error)")
                }
            }
        }
    }

    private func isHeldAtMaximum(_ info: FanInfo) -> Bool {
        guard let ownership = writer.ownership(of: info.index), !ownership.releasePending,
              let applied = ownership.appliedRPM,
              let limits = try? FanKeyReader.limits(smc: smc, fan: info.index) else { return false }
        return applied >= limits.max
    }

    /// The failsafe cleared: failsafe-only holds go back to auto; client holds STAY at maximum until
    /// their client sends a fresh `set` (or its lease lapses, which releases them as usual).
    ///
    /// Restoring the client's pre-failsafe target instead dropped the fans from maximum to a speed
    /// chosen for a cooler machine in one step; the temperature climbed straight back and the
    /// failsafe limit-cycled (11 times in one afternoon on the M4 Pro). The client's controller
    /// ramps down from maximum on its own terms, and it re-sends the moment it sees the failsafe
    /// clear, so the extra time at maximum is about a second.
    private func restoreAfterFailsafe(now: TimeInterval) {
        for fan in holds.keys.sorted() {
            guard let hold = holds[fan] else { continue }
            if hold.owner != nil {
                holds[fan]?.clientRPM = nil      // stale: the next `set` provides a fresh one
            } else if config.guardEnabled {
                // Releasing at 93 C hands the fans to macOS at minimum speed and the failsafe trips
                // again; the guard keeps them until the hot set has really cooled.
                if hold.guardSince == nil { holds[fan]?.guardSince = now }
            } else {
                holds[fan] = nil
                writer.release(fan: fan, reason: "failsafe cleared")
            }
        }
        guardCoolSince = nil
    }

    // MARK: - Release helpers

    /// - Parameter involuntary: the connection died (socket closed without `bye`); the guard may then
    ///   keep the fans at maximum. An explicit `bye` is always a plain release.
    private func releaseHolds(ownedBy connection: Int, reason: String, involuntary: Bool) {
        let now = clock()
        for fan in holds.keys.sorted() where holds[fan]?.owner == connection {
            if involuntary {
                guardOrRelease(fan: fan, now: now, reason: reason)
            } else if failsafe.isHot {
                holds[fan]?.owner = nil
                holds[fan]?.clientRPM = nil
                holds[fan]?.leaseExpiry = nil
            } else {
                holds[fan] = nil
                writer.release(fan: fan, reason: reason)
            }
        }
    }

    // MARK: - Guard (docs/SPEC.md 4.5 #14)

    /// The fan is in manual mode right now. The guard only ever retargets such a fan: writing the
    /// target of an owned fan whose mode macOS has changed would re-engage manual mode over it, and
    /// over an idle-stopped (mode 3) fan that is the 2026-11-27 incident.
    private func isManual(_ info: FanInfo) -> Bool {
        FanKeyReader.mode(smc: smc, fan: info) == 1
    }

    /// A client-held fan lost its client involuntarily (socket closed without `bye`, or lease expired).
    /// Keeps it at maximum as a guard hold when the machine is warm, otherwise releases it as before.
    /// Never starts a takeover: it only retargets a fan the helper already owns in manual mode.
    private func guardOrRelease(fan: Int, now: TimeInterval, reason: String) {
        // 1. Failsafe hot: the failsafe keeps the fan; remember that the guard may continue afterwards.
        func keepForFailsafe() {
            holds[fan]?.owner = nil
            holds[fan]?.clientRPM = nil
            holds[fan]?.leaseExpiry = nil
            holds[fan]?.guardSince = config.guardEnabled ? now : nil
        }
        if failsafe.isHot {
            keepForFailsafe()
            return
        }
        // 2. A fresh hot-set reading (the sample may itself change the failsafe state).
        if lastHotSampleAt.map({ now - $0 > 1.5 }) ?? true { sampleHotSet(now: now) }
        if failsafe.isHot {
            if holds[fan] != nil { keepForFailsafe() }
            return
        }
        guard let previous = holds[fan] else { return }   // blind released everything

        // 3. Every condition must hold.
        if config.guardEnabled, !shuttingDown, failsafe.state == .normal,
           let temp = lastHotReading?.maxTempC, temp >= config.guardHoldAboveC,
           writer.isOwned(fan), writer.ownership(of: fan)?.releasePending != true,
           let info = topology.fan(fan), info.backend.canControl, isManual(info) {
            // 4. Retarget the fan we already own to maximum and mark it as a guard hold.
            do {
                try writer.takeover(fan: fan, rpm: info.maxRPM)
                holds[fan] = Hold(owner: nil, clientRPM: nil, leaseExpiry: nil, since: previous.since, guardSince: now)
                HelperLog.warning("fan \(fan): \(reason) at \(String(format: "%.1f", temp)) C; guard holds it at maximum until the hot set stays below \(Int(config.guardReleaseBelowC)) C for \(Int(config.guardCoolSeconds)) s")
            } catch {
                recordError("guard could not hold fan \(fan) at maximum: \(error)")
                holds[fan] = nil
                writer.release(fan: fan, reason: "guard could not hold maximum: \(error)")
            }
            return
        }
        // 5. Cool, on the adapter: park at minimum so macOS cannot idle-stop the fan.
        if config.guardEnabled, !shuttingDown, failsafe.state == .normal, onACPower(),
           writer.isOwned(fan), writer.ownership(of: fan)?.releasePending != true,
           let info = topology.fan(fan), info.backend.canControl, isManual(info) {
            park(fan: fan, info: info, since: previous.since, now: now, reason: "\(reason) while cool")
            return
        }
        // 6. Today's behaviour.
        if reason == "lease expired" { HelperLog.warning("fan \(fan): lease expired, returning to auto") }
        holds[fan] = nil
        writer.release(fan: fan, reason: reason)
    }

    /// Retargets an owned manual fan to its minimum and marks it as a parked guard hold. The helper
    /// does not know the app's hold floor (`Policy.hold.floorPercent`); the minimum is the floor here.
    @discardableResult
    private func park(fan: Int, info: FanInfo, since: TimeInterval, now: TimeInterval, reason: String) -> Bool {
        do {
            try writer.takeover(fan: fan, rpm: info.minRPM)
            holds[fan] = Hold(owner: nil, clientRPM: nil, leaseExpiry: nil, since: since, guardSince: now, parked: true)
            HelperLog.info("fan \(fan): \(reason) on the adapter; parked at minimum (not released into idle stop)")
            return true
        } catch {
            recordError("guard could not park fan \(fan) at minimum: \(error)")
            holds[fan] = nil
            writer.release(fan: fan, reason: "guard could not park: \(error)")
            return false
        }
    }

    /// A parked fan outlasts a switch to battery by this long (a flapping charger connection).
    public static let parkedBatteryGraceSeconds: TimeInterval = 60
    /// Since when the Mac has been on battery while a fan was parked (nil: on the adapter).
    private var batterySince: TimeInterval?

    /// Tick step: ends guard holds once the hot set has stayed cool (or the time limit passed) and
    /// keeps the rest at maximum. Does nothing while the failsafe is hot: it holds maximum itself.
    private func guardStep(now: TimeInterval) {
        let guards = holds.keys.sorted().filter { holds[$0]?.guardSince != nil }
        if guards.isEmpty {
            guardCoolSince = nil
            batterySince = nil
            return
        }
        guard !failsafe.isHot else { return }
        if let t = lastHotReading?.maxTempC, t < config.guardReleaseBelowC {
            guardCoolSince = guardCoolSince ?? now
        } else {
            guardCoolSince = nil      // warm again, or no reading (the blind path owns that case)
        }
        let cooled = guardCoolSince.map { now - $0 >= config.guardCoolSeconds } ?? false
        let hot = (lastHotReading?.maxTempC).map { $0 >= config.guardHoldAboveC } ?? false
        if onACPower() {
            batterySince = nil
        } else if batterySince == nil {
            batterySince = now
        }
        let batteryLong = batterySince.map { now - $0 >= Self.parkedBatteryGraceSeconds } ?? false
        for fan in guards {
            guard let since = holds[fan]?.guardSince, let parked = holds[fan]?.parked else { continue }
            if now - since >= config.guardMaxSeconds {
                holds[fan] = nil
                writer.release(fan: fan, reason: "guard: time limit")
            } else if parked {
                // Parked at minimum: escalate to maximum when the Mac gets hot; leave it after a minute on battery.
                if hot {
                    holds[fan]?.parked = false    // falls through to the retarget to maximum below
                    HelperLog.warning("fan \(fan): parked fan, hot set reached \(Int(config.guardHoldAboveC)) C; guard raises it to maximum")
                } else {
                    if batteryLong {
                        holds[fan] = nil
                        writer.release(fan: fan, reason: "guard: parked fan released on battery")
                    }
                    continue
                }
            } else if cooled {
                if onACPower(), let info = topology.fan(fan), writer.isOwned(fan), isManual(info) {
                    park(fan: fan, info: info, since: holds[fan]?.since ?? now, now: now, reason: "guard: cooled")
                } else {
                    holds[fan] = nil
                    writer.release(fan: fan, reason: "guard: cooled")
                }
                continue
            }
            if holds[fan]?.parked == true { continue }
            if let info = topology.fan(fan), writer.isOwned(fan), isManual(info), !isHeldAtMaximum(info) {
                // Only a fan we already own in manual mode is retargeted; anything else is left to the
                // reassertion and ownership sweep below, which hand it back.
                do { try writer.takeover(fan: fan, rpm: info.maxRPM) } catch {
                    recordError("guard could not hold fan \(fan) at maximum: \(error)")
                    holds[fan] = nil
                    writer.release(fan: fan, reason: "guard could not hold maximum: \(error)")
                }
            }
        }
    }

    private func releaseEverything(reason: String) {
        holds.removeAll()
        writer.releaseAll(reason: reason)
    }

    private func recordError(_ message: String) {
        lastError = "\(ISO8601DateFormatter().string(from: Date())) \(message)"
        HelperLog.debug("lastError: \(message)")
    }
}
