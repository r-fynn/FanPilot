import FanPilotKit
import Foundation

/// The Phase 0 hardware validation (docs/SPEC.md 2.10): does this Mac honor manual fan control, and
/// does the fan always get back to the system?
///
///     (a) read-only dump of the fan keys and the hot set
///     (b) fan to manual mode with nothing else changed (on a busy machine: holding its current speed
///         as the target); read back now and after 2 s (does the OS revert?), watching the temperature
///     (c) target = minimum + 10 % of the range; sample the actual RPM every 0.5 s for 15 s
///     (d) release; verify the mode is back to auto and stays there
///
/// It drives the real `FanWriter`, so a pass here validates the same code path the helper uses.
/// Safety: refuses to start above 80 C, aborts and releases if the hot set reaches 90 C, always
/// releases on the way out (also when a step fails or the user interrupts), and leaves all other
/// fans alone.
public final class HardwareSelfTest {
    public struct Settings: Equatable, Sendable {
        public var fan = 0
        public var maxStartTempC: Double = 80
        public var abortTempC: Double = 90
        /// How long manual mode must hold with no target set (step b).
        public var observeModeSeconds: TimeInterval = 2
        public var spinSeconds: TimeInterval = 15
        public var sampleInterval: TimeInterval = 0.5
        /// Target as a fraction of `[Mn, Mx]` above the minimum.
        public var spinFraction = 0.10
        /// The fan counts as responding once its actual speed exceeds this.
        public var spinThresholdRPM: Double = 0
        /// The fan follows the target if its last sampled speed is this close (fraction of the range).
        /// Peak > 0 alone proves nothing when the fan was already spinning (a test under load).
        public var followToleranceFraction = 0.10
        public init() {}
    }

    public struct Step: Equatable, Sendable {
        public enum Status: String, Sendable { case pass, fail, info, abort }
        public var name: String
        public var status: Status
        public var detail: String
    }

    public struct Report: Equatable, Sendable {
        public var steps: [Step]
        public var passed: Bool
        public var verdict: String
    }

    private let smc: SMCClient
    private let hotSet: HotSetProvider
    private let settings: Settings
    private let sleeper: (TimeInterval) -> Void
    private let shouldAbort: () -> Bool
    private let output: (String) -> Void
    private var steps: [Step] = []

    public init(smc: SMCClient,
                hotSet: HotSetProvider,
                settings: Settings = Settings(),
                sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                shouldAbort: @escaping () -> Bool = { false },
                output: @escaping (String) -> Void = { print($0) }) {
        self.smc = smc
        self.hotSet = hotSet
        self.settings = settings
        self.sleeper = sleep
        self.shouldAbort = shouldAbort
        self.output = output
    }

    // MARK: Run

    public func run() -> Report {
        steps = []
        let topology = FanTopology.discover(smc: smc)

        // (a) Read-only dump.
        output("== (a) read-only state ==")
        record("topology", .info, describe(topology))
        guard let info = topology.fan(settings.fan) else {
            return finish(false, "fan \(settings.fan) does not exist on this Mac", step: "fan")
        }
        guard info.backend.canControl else {
            let reason = topology.unusableReasons[info.index] ?? "no usable backend"
            return finish(false, "fan \(info.index) cannot be controlled (\(reason)); FanPilot would be monitor-only here", step: "fan")
        }
        record("fan \(info.index)", .info, "\(info.backend.kind) mode key \(info.modeKey ?? "-") limits \(Int(info.minRPM))...\(Int(info.maxRPM)) RPM")
        let target = (info.minRPM + settings.spinFraction * (info.maxRPM - info.minRPM)).rounded()
        var currentRPM: Double?
        if let reading = try? FanKeyReader.reading(smc: smc, fan: info) {
            record("current", .info, "actual \(FanKeyReader.rpmText(reading.actualRPM)) RPM, target \(FanKeyReader.rpmText(reading.targetRPM)), \(CLISupport.modeText(reading.mode))")
            if reading.mode == 1 {
                return finish(false, "the fan is already in \(CLISupport.modeText(reading.mode)); another tool or a previous run controls it. Run 'fanpilotctl auto all' first", step: "precondition")
            }
            currentRPM = reading.actualRPM
        }

        // On a busy machine (the system already runs the fan above its minimum) a target above the
        // current speed only adds cooling: step (b) holds the system's own speed, (c) runs faster,
        // and an abort hands the fan back to the system. So the one limit that matters is the abort
        // at the failsafe ceiling; starting below it is safe. An idle machine keeps the conservative
        // limits.
        let coolingOnly = currentRPM.map { $0 > info.minRPM && target > $0 } ?? false
        let startLimit = coolingOnly ? Constants.failsafeTempMaxC : settings.maxStartTempC
        let abortLimit = coolingOnly ? Constants.failsafeTempMaxC : settings.abortTempC
        if coolingOnly {
            record("direction", .info, "target \(Int(target)) RPM is above the current speed: cooling only, limits \(Int(startLimit)) C to start, \(Int(abortLimit)) C to abort")
        }

        let hot = hotSet.read()
        record("hot set", .info, "hottest \(CLISupport.tempText(hot.maxTempC)) over \(hot.sensorCount) sensors (\(hot.hottest ?? "-"))")
        guard let startTemp = hot.maxTempC else {
            return finish(false, "no temperature can be read; refusing to touch the fans blind", step: "precondition")
        }
        guard coolingOnly ? startTemp < startLimit : startTemp <= startLimit else {
            let hint = coolingOnly ? "let it cool down" : "let it cool down, or run with --percent 75 to test by speeding the fan up instead"
            return finish(false, "the machine is at \(CLISupport.tempText(startTemp)), above the \(Int(startLimit)) C limit for this test; \(hint)", step: "precondition")
        }

        let writer = FanWriter(smc: smc, topology: topology, sleep: sleeper)
        let report = hardwareSteps(writer: writer, info: info, target: target, abortTempC: abortLimit,
                                   holdRPM: coolingOnly ? currentRPM : nil)
        // Whatever happened above, nothing may be left in manual mode.
        writer.releaseAll(reason: "selftest cleanup")
        _ = writer.forceRelease(fan: info.index, reason: "selftest cleanup")
        writer.resetFtstIfDue(now: 0, force: true)   // a one-shot tool cannot wait for the deferred reset
        if let mode = FanKeyReader.mode(smc: smc, fan: info), mode == 1 {
            record("cleanup", .fail, "the fan is STILL in mode \(mode). Run 'sudo fanpilotctl auto all' now")
            return Report(steps: steps, passed: false, verdict: "FAIL: the fan could not be returned to auto")
        }
        return report
    }

    // MARK: Steps b - d

    /// - Parameter holdRPM: on a busy machine (cooling-only mode) the speed the system was running the
    ///   fan at. Manual mode with no target would leave whatever stale target the key holds (often
    ///   the minimum) in charge of a warm machine, so step (b) writes this speed as the target
    ///   together with the mode switch.
    private func hardwareSteps(writer: FanWriter, info: FanInfo, target: Double, abortTempC: Double,
                               holdRPM: Double? = nil) -> Report {
        // (b) Manual mode alone (or, warm, manual mode holding the current speed).
        output("== (b) manual mode ==")
        do {
            if let holdRPM {
                let held = try writer.takeover(fan: info.index, rpm: holdRPM)
                record("held speed", .info, "\(Int(held.applied)) RPM, the speed the system had chosen (the machine is warm)")
            } else {
                try writer.engageManualMode(fan: info.index)
            }
        } catch {
            return finish(false, "the SMC rejected manual mode: \(error)", step: "manual mode")
        }
        let right = FanKeyReader.mode(smc: smc, fan: info)
        record("mode right after the write", right == 1 ? .pass : .fail, "reads \(right.map(String.init) ?? "unreadable")")
        guard right == 1 else {
            return finish(false, "manual mode did not stick", step: "manual mode")
        }
        if let failure = observe(seconds: settings.observeModeSeconds, abortTempC: abortTempC) { return failure }
        let later = FanKeyReader.mode(smc: smc, fan: info)
        guard later == 1 else {
            record("mode after \(settings.observeModeSeconds) s", .fail,
                   "reads \(later.map(String.init) ?? "unreadable"): the OS reverted it")
            return finish(false, "RISK R1 confirmed: this macOS/firmware takes manual mode away again (thermalmonitord). Fan control would have to stay monitor-only unless a different unlock is found", step: "manual mode")
        }
        record("mode after \(settings.observeModeSeconds) s", .pass, "still manual: the OS did not revert it")
        if abortRequested() { return abortReport() }

        // (c) Spin the fan.
        output("== (c) spin up ==")
        let write: FanWrite
        do {
            write = try writer.setTarget(fan: info.index, rpm: target)
        } catch {
            return finish(false, "the SMC rejected the target: \(error)", step: "target")
        }
        record("target", .info, "\(Int(write.applied)) RPM (minimum + \(Int(settings.spinFraction * 100)) % of the range)")

        var peak = 0.0
        var last = -1.0
        var changes = 0
        var elapsed: TimeInterval = 0
        while elapsed <= settings.spinSeconds {
            if abortRequested() { return abortReport() }
            let temp = hotSet.read().maxTempC
            let actual = (try? FanKeyReader.readRPM(smc: smc, fan: info.index, suffix: .actual)) ?? -1
            let tg = (try? FanKeyReader.readRPM(smc: smc, fan: info.index, suffix: .target)) ?? -1
            let mode = FanKeyReader.mode(smc: smc, fan: info).map(Int.init) ?? -1
            output(String(format: "  t=%4.1f s  actual %5.0f RPM  target %5.0f  mode %d  hot set %@",
                          elapsed, actual, tg, mode, CLISupport.tempText(temp)))
            peak = max(peak, actual)
            last = actual
            if mode != 1 || abs(tg - write.applied) > FanWriter.reassertToleranceRPM { changes += 1 }
            guard let temp else {
                record("temperature", .abort, "no temperature readable during the test")
                return finish(false, "aborted: lost sight of the temperatures", step: "spin")
            }
            if temp >= abortTempC {
                record("temperature", .abort, "\(CLISupport.tempText(temp)) reached the abort limit of \(Int(abortTempC)) C")
                return finish(false, "aborted: the machine got too hot during the test", step: "spin")
            }
            if elapsed >= settings.spinSeconds { break }
            sleep(settings.sampleInterval)
            elapsed += settings.sampleInterval
        }
        record("peak actual speed", peak > settings.spinThresholdRPM ? .pass : .fail,
               "\(Int(peak)) RPM against a target of \(Int(write.applied))")
        if changes > 0 {
            record("OS interference", .info, "mode or target was changed behind our back in \(changes) of the samples (the helper's reassertion loop would correct this)")
        }
        guard peak > settings.spinThresholdRPM else {
            return finish(false, "the fan never responded to the target: manual mode is accepted but has no effect (RISK R1/R2)", step: "spin")
        }
        let tolerance = settings.followToleranceFraction * (info.maxRPM - info.minRPM)
        let follows = abs(last - write.applied) <= tolerance
        record("follows the target", follows ? .pass : .fail,
               "last sample \(Int(last)) RPM, target \(Int(write.applied)), tolerance \(Int(tolerance))")
        guard follows else {
            return finish(false, "the fan spins but did not settle at the target: manual mode is accepted but the target is not honored (RISK R2)", step: "spin")
        }

        // (d) Release.
        output("== (d) release ==")
        let outcome = writer.release(fan: info.index, reason: "selftest step d")
        let afterRelease = FanKeyReader.mode(smc: smc, fan: info)
        guard outcome == .released, FanKeyReader.isSystemControlled(afterRelease) else {
            return finish(false, "release did not return the fan to auto (mode \(afterRelease.map(String.init) ?? "unreadable"))", step: "release")
        }
        record("mode after release", .pass, "reads 0 (auto)")
        sleep(settings.observeModeSeconds)
        let settled = FanKeyReader.mode(smc: smc, fan: info)
        record("mode \(settings.observeModeSeconds) s later", FanKeyReader.isSystemControlled(settled) ? .pass : .fail, "reads \(settled.map(String.init) ?? "unreadable")")
        let tail = (try? FanKeyReader.readRPM(smc: smc, fan: info.index, suffix: .actual)) ?? -1
        record("actual speed afterwards", .info, "\(Int(tail)) RPM (the system takes over from here)")
        guard FanKeyReader.isSystemControlled(settled) else {
            return finish(false, "the OS put the fan back into manual mode after the release", step: "release")
        }
        return finish(true, "PASS: manual mode holds, the fan follows the target, and release returns it to the system", step: "verdict")
    }

    // MARK: Helpers

    /// Waits `seconds` while sampling the hot set every `sampleInterval`, as step (c) does: the fan is
    /// in manual mode during the wait, so the machine must not be left to heat up unwatched.
    /// - Returns: a failed report if the temperature is lost or reaches the abort limit (or the user
    ///   interrupts), nil when the wait completed.
    private func observe(seconds: TimeInterval, abortTempC: Double) -> Report? {
        var elapsed: TimeInterval = 0
        while true {
            if abortRequested() { return abortReport() }
            guard let temp = hotSet.read().maxTempC else {
                record("temperature", .abort, "no temperature readable during the test")
                return finish(false, "aborted: lost sight of the temperatures", step: "manual mode")
            }
            if temp >= abortTempC {
                record("temperature", .abort, "\(CLISupport.tempText(temp)) reached the abort limit of \(Int(abortTempC)) C")
                return finish(false, "aborted: the machine got too hot during the test", step: "manual mode")
            }
            if elapsed >= seconds { return nil }
            let step = min(settings.sampleInterval > 0 ? settings.sampleInterval : seconds, seconds - elapsed)
            sleep(step)
            elapsed += step
        }
    }

    private func sleep(_ seconds: TimeInterval) {
        // Sleep in slices so an interrupt is noticed quickly.
        var remaining = seconds
        while remaining > 0 {
            let slice = min(remaining, 0.25)
            sleeper(slice)
            remaining -= slice
            if shouldAbort() { return }
        }
    }

    private func abortRequested() -> Bool { shouldAbort() }

    private func abortReport() -> Report {
        record("interrupt", .abort, "stopped by the user")
        return finish(false, "aborted by the user; the fan is being returned to auto", step: "abort")
    }

    private func describe(_ topology: FanTopology) -> String {
        var parts = ["FNum \(topology.reportedFanCount)"]
        parts.append("Ftst \(topology.hasFtst ? "present" : "absent")")
        parts.append("DICT \(topology.hasDICT ? "present" : "absent")")
        if let note = topology.discoveryNote { parts.append(note) }
        return parts.joined(separator: ", ")
    }

    private func record(_ name: String, _ status: Step.Status, _ detail: String) {
        steps.append(Step(name: name, status: status, detail: detail))
        let tag: String
        switch status {
        case .pass: tag = "PASS "
        case .fail: tag = "FAIL "
        case .info: tag = "info "
        case .abort: tag = "ABORT"
        }
        output("[\(tag)] \(name): \(detail)")
    }

    private func finish(_ passed: Bool, _ verdict: String, step: String) -> Report {
        record(step, passed ? .pass : .fail, verdict)
        return Report(steps: steps, passed: passed, verdict: verdict)
    }
}
