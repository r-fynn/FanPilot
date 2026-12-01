import Foundation
import FanPilotKit

/// What to do with one fan this tick.
public struct FanDirective: Equatable, Sendable, Identifiable {
    public var fanIndex: Int
    public var command: FanCommand
    /// The command differs from the last one handed out (a different RPM by at least
    /// `Configuration.minChangeRPM`, or auto <-> rpm). Always true after `markNeedsResend`.
    public var changed: Bool
    /// Send this to the helper now: `changed`, or a speed command that has not been repeated for
    /// `refreshIntervalSeconds` (keeps the helper's lease alive and re-asserts after a lost send).
    public var shouldSend: Bool
    /// The mode that produced the command.
    public var mode: ControlMode
    /// Where the speed is heading: the ramp goal in Boost/Curve, the fixed target in Manual/Max.
    public var goalRPM: Double?
    public var isRamping: Bool

    public var id: Int { fanIndex }
}

/// What decides a demand-driven (Boost, Curve, Target) fan's speed this tick: the term that won
/// when the demands were combined. For the UI ("Curve on CPU at 84 C", "Battery 38 C", ...).
public enum DemandDriver: Equatable, Sendable {
    /// The curve, with its input and the smoothed temperature it read.
    case curve(source: SensorSelector, tempC: Double?)
    /// Target mode's controller, with the (smoothed) hot-set temperature it regulates.
    case target(tempC: Double?)
    /// The winning Auto Boost rule.
    case boost(ruleID: UUID)
    /// Battery-aware cooling, with the battery temperature.
    case battery(tempC: Double)
    /// Power feedforward, with the SoC power it reacted to.
    case feedforward(watts: Double)
    /// The winning term asked for more than `Policy.maxAutoPercent`; the ceiling decides.
    case ceiling(percent: Double)
    /// The hot set is near the failsafe temperature: full speed.
    case emergency(tempC: Double)
    /// The mode's own input is gone (its sensor, or every temperature): the fan goes back to the
    /// system whatever battery or feedforward would ask.
    case lost
    /// Smart Cooling's thermal term won (power baseline plus temperature trim); `watts` is the
    /// smoothed SoC power, `tempC` the chip temperature the trim steers (nil before the first one).
    case thermal(watts: Double, tempC: Double?)
    /// The chip is at or above `PowerFloorSettings.dangerC` and still rising: full speed at once
    /// (up to `Policy.maxAutoPercent`).
    case danger(tempC: Double)
    /// Nothing asks for the fan; held at the floor on the adapter.
    case hold
    /// macOS has the fan stopped (mode 3); waiting for it to spin.
    case idleStopped
    /// Nothing asks for the fan: it eases to its minimum and is released (or stays released).
    case idle
}

/// Everything one `FanController.update` produces.
public struct ControllerOutput: Equatable, Sendable {
    /// One entry per input fan, ordered by fan index.
    public var directives: [FanDirective]
    /// The hot set came within `emergencyMarginC` of the failsafe temperature and has not yet
    /// dropped below `failsafe - emergencyExitMarginC`: Boost, Curve and Target fans run at full
    /// speed, reached without a ramp.
    public var emergency: Bool
    /// No temperature has been readable for `blindTimeoutSeconds`: Boost and Curve fans were
    /// released to auto.
    public var sensorsLost: Bool
    public var activeBoostRuleIDs: [UUID]
    /// Percent the curve currently demands, if any fan uses the curve.
    public var curvePercent: Double?
    /// Percent the battery-aware cooling currently demands, if any fan is demand-driven and the
    /// battery is warm enough.
    public var batteryPercent: Double?
    /// Percent the power feedforward currently demands, if any.
    public var feedforwardPercent: Double?
    /// Percent the thermal term (power baseline plus temperature trim, `PowerFloorSettings`)
    /// currently demands, if any. The name predates the thermal term; CSV logs keep the column.
    public var powerFloorPercent: Double?
    /// What decides each Boost, Curve or Target fan's speed, by fan index. Other modes have no entry.
    public var drivers: [Int: DemandDriver]

    public init(directives: [FanDirective], emergency: Bool, sensorsLost: Bool, activeBoostRuleIDs: [UUID],
                curvePercent: Double? = nil, batteryPercent: Double? = nil, feedforwardPercent: Double? = nil,
                powerFloorPercent: Double? = nil, drivers: [Int: DemandDriver] = [:]) {
        self.directives = directives
        self.emergency = emergency
        self.sensorsLost = sensorsLost
        self.activeBoostRuleIDs = activeBoostRuleIDs
        self.curvePercent = curvePercent
        self.batteryPercent = batteryPercent
        self.feedforwardPercent = feedforwardPercent
        self.powerFloorPercent = powerFloorPercent
        self.drivers = drivers
    }

    public func directive(forFan index: Int) -> FanDirective? {
        directives.first { $0.fanIndex == index }
    }

    public func driver(forFan index: Int) -> DemandDriver? { drivers[index] }

    /// The directives the caller must act on now.
    public var commandsToSend: [FanDirective] { directives.filter(\.shouldSend) }
}

/// Orchestrates fan control from the user's policy (docs/SPEC.md 5): pure and deterministic. The
/// caller supplies the policy, the fans, the latest temperatures, the power source and the time;
/// it gets back what each fan should do. Nothing here touches the helper or the clock.
///
/// Modes per fan:
/// - auto: `.auto`. A fan we were holding is first eased down to its minimum over
///   `handBackSeconds`, then released (at once in an emergency or with the sensors lost).
/// - manual: the stored RPM or percent (percent 0 = the fan minimum), reached through the same
///   ramp as the demand modes (never released to auto by itself). With `linkFans`, fans in
///   manual mode follow the lowest-index manual fan by normalized position, so a stale or
///   hand-edited policy cannot drive linked fans apart. See `Policy.applyManualRPM` for the edit
///   side.
/// - max: the fan maximum, reached through the ramp (never released).
/// - boost: `BoostEngine` rules, then ramp and release (`DemandFollower`).
/// - curve: `CurveEngine`, then the same ramp and release. A curve value of exactly 0% means "no
///   demand" and is released to auto after the usual delay; the ramp times and release delay
///   come from `policy.boost`.
/// - target: `TargetEngine` (PI on the hot set towards `policy.targetTempC`), then the same ramp
///   and release as the curve, 0% included.
///
/// Boost, Curve and Target fans additionally follow the maximum of the mode's demand, the battery
/// demand (`BatteryDemand`, with its trend lookahead), the power feedforward demand
/// (`FeedforwardEngine`) and the thermal term (`ThermalEngine`: SoC power baseline plus a bounded PI
/// trim on the chip's `highest` towards `PowerFloorSettings.targetC`; its danger rule snaps to full
/// speed when the chip is at `dangerC` and rising). On the power adapter (and for `adapterGraceSeconds`
/// after leaving it) `Policy.hold.floorPercent` is the least such a fan gets, also with all of them
/// nil, and the hold takes a released fan without the engage delay; on battery a fan nothing asks
/// for is eased to its minimum and released as usual. A fan macOS has stopped
/// at idle (`FanInput.idleStopped`) is left alone until macOS spins it, unless we already follow it. A released fan is taken over only
/// once that demand has lasted `BoostSettings.engageDelaySeconds`.
///
/// Wanting nothing is not the same as seeing nothing: when the mode's own input is gone (the curve's
/// sensor went stale, Target has no hot-set temperature, every rule of a Boost fan lost its sensor),
/// feedforward and the thermal term are ignored and, unless the battery asks, the fan takes the
/// no-demand path back to the system (no hold). The battery demand still counts: it has its own
/// valid sensor, and a warm pack is cooled whatever the chip sensor does. Chip safety in that state
/// stays with the emergency bypass (hot set, not the mode's sensor) and the helper's failsafe, and
/// the fan goes back to the system as soon as the battery stops asking.
///
/// Emergency: when the hot set reaches the failsafe temperature minus `emergencyMarginC`, every
/// Boost, Curve and Target fan is driven to full speed without a ramp (and without the engage delay)
/// until the hot set drops below the failsafe temperature minus `emergencyExitMarginC`. Manual and
/// Max are not overridden here; the root helper's own failsafe (SPEC 4.5 #6) is the last line of
/// defense. When the helper's failsafe clears it keeps the fans at maximum until the app sends a
/// fresh target, so the speed comes down through this controller's ramp, not in one step.
public struct FanController: Sendable {
    public struct Configuration: Equatable, Sendable {
        /// The helper's failsafe temperature; the emergency threshold is this minus the margin.
        public var failsafeTempC: Double
        public var emergencyMarginC: Double
        /// The emergency ends only below `failsafeTempC - emergencyExitMarginC`. Without the gap a
        /// hot set hovering at the threshold would toggle full speed on and off every sample.
        public var emergencyExitMarginC: Double
        /// A speed command is repeated at least this often (SPEC 5.1: 5 s).
        public var refreshIntervalSeconds: TimeInterval
        /// With no readable temperature for this long, Boost/Curve fans go back to auto (the
        /// helper does the same after 10 s of blindness).
        public var blindTimeoutSeconds: TimeInterval
        /// Smallest speed difference that counts as a change (SPEC 5.1: 1 RPM).
        public var minChangeRPM: Double

        public init(failsafeTempC: Double = Constants.defaultFailsafeTempC,
                    emergencyMarginC: Double = 5,
                    emergencyExitMarginC: Double = 8,
                    refreshIntervalSeconds: TimeInterval = Constants.heartbeatIntervalSeconds,
                    blindTimeoutSeconds: TimeInterval = 10,
                    minChangeRPM: Double = 1) {
            self.failsafeTempC = failsafeTempC
            self.emergencyMarginC = emergencyMarginC
            self.emergencyExitMarginC = Swift.max(emergencyExitMarginC, emergencyMarginC)
            self.refreshIntervalSeconds = refreshIntervalSeconds
            self.blindTimeoutSeconds = blindTimeoutSeconds
            self.minChangeRPM = minChangeRPM
        }

        public var emergencyThresholdC: Double { failsafeTempC - emergencyMarginC }
        public var emergencyExitC: Double { failsafeTempC - emergencyExitMarginC }
    }

    /// A fan we hold whose mode becomes Auto is eased down to its minimum over this long before it
    /// is released. Released at speed, macOS first drops it to the minimum for about 3 s (measured
    /// 7400 -> 2604 RPM) and then picks its own speed: a lurch either way.
    public static let handBackSeconds: Double = 8

    /// The adapter hold (`Policy.hold`) outlasts a switch to battery by this long, so a flapping
    /// charger connection (seen: several 1-10 s drops within ten minutes) does not hand the fans to
    /// macOS, which idle-stops them and the next hold cannot take them back. Only after the Mac was on
    /// the adapter since the last `reset`: starting on battery holds nothing.
    public static let adapterGraceSeconds: TimeInterval = 60

    private struct FanState: Sendable {
        var mode: ControlMode?
        var follower = DemandFollower()
        var lastSent: FanCommand = .auto
        var lastSentAt: TimeInterval?
        var forceResend = false
    }

    public var configuration: Configuration
    private var boost = BoostEngine()
    private var curve = CurveEngine()
    private var target = TargetEngine()
    private var feedforward = FeedforwardEngine()
    private var thermal = ThermalEngine()
    private var batteryTrend = BatteryTrend()
    /// Which way the thermal trim's integral may move, from the previous tick's combination.
    private var thermalGate = IntegralGate.open
    private var fanStates: [Int: FanState] = [:]
    private var blindSince: TimeInterval?
    private var emergencyActive = false
    /// Last update on the adapter (for `adapterGraceSeconds`).
    private var adapterSeenAt: TimeInterval?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Forgets all state and assumes every fan is in auto. Call after sleep/wake (the app has sent
    /// `auto all`), after reconnecting to a restarted helper, or when the fan set changes.
    public mutating func reset() {
        boost.reset()
        curve.reset()
        target.reset()
        feedforward.reset()
        thermal.reset()
        batteryTrend.reset()
        thermalGate = .open
        fanStates.removeAll()
        blindSince = nil
        emergencyActive = false
        adapterSeenAt = nil
    }

    /// The last command may not have reached the helper (send failed, reconnect, helper reports
    /// the fan is no longer owned): the next `update` flags the fan as changed again.
    /// `fan == nil` marks every fan.
    public mutating func markNeedsResend(fan: Int? = nil) {
        for index in fanStates.keys where fan == nil || fan == index {
            fanStates[index]?.forceResend = true
        }
    }

    /// The helper refused to take over `fan` because macOS stopped it at idle: the fan is not ours,
    /// so stop following it. The next `update` then gates it as idle-stopped instead of commanding it.
    public mutating func releaseFollower(fan: Int) {
        fanStates[fan]?.follower.reset()
        fanStates[fan]?.forceResend = true
    }

    // MARK: Update

    public mutating func update(policy: Policy, fans fanInputs: [FanInput], temps: TemperatureInputs,
                                powerSource: PowerSource, powerW: Double? = nil,
                                now: TimeInterval) -> ControllerOutput {
        let parameters = DemandFollower.Parameters(policy.boost.normalized())
        // Manual and Max are explicit user choices: they take the fan at once.
        var explicitParameters = parameters
        explicitParameters.engageDelaySeconds = 0
        explicitParameters.goalDeadbandPercent = 0      // a slider value is meant exactly
        let inputs = Dictionary(fanInputs.map { ($0.index, $0) }, uniquingKeysWith: { _, last in last })
        let order = inputs.keys.sorted()
        fanStates = fanStates.filter { inputs[$0.key] != nil }

        let emergency = updateEmergency(temps.emergencyTemperature)
        let autoCap = policy.maxAutoPercent.isFinite ? min(max(policy.maxAutoPercent, 40), 100) : 100

        if temps.hasData {
            blindSince = nil
        } else if blindSince == nil {
            blindSince = now
        }
        let sensorsLost = blindSince.map { now - $0 >= configuration.blindTimeoutSeconds } ?? false

        // The adapter hold, with its grace period after a switch to battery.
        if powerSource == .adapter { adapterSeenAt = now }
        let hold = policy.hold.normalized()
        let holdsOnAdapter = hold.onAdapter
            && (powerSource == .adapter || adapterSeenAt.map { now - $0 < Self.adapterGraceSeconds } ?? false)
        let holdFloor = min(hold.floorPercent, autoCap)

        // Pass 1: which fans we control and in which mode; per-fan state on mode changes.
        var modes: [Int: ControlMode] = [:]
        for index in order {
            guard let fan = inputs[index], fan.canControl, fan.limits.isUsable else {
                fanStates[index] = nil
                continue
            }
            let mode = policy.fanPolicy(at: index).mode
            modes[index] = mode
            var state = fanStates[index] ?? FanState()
            if state.mode != mode {
                // Every switch keeps a follower that holds the fan, so the fan keeps its speed and
                // ramps on: between controlled modes, into Auto (the hand-back ramp) and out of a
                // hand-back that has not finished. A released follower starts afresh.
                if !state.follower.isFollowing { state.follower.reset() }
                state.mode = mode
            }
            fanStates[index] = state
        }

        let boostFans = order.filter { modes[$0] == .boost }
        let curveFans = order.filter { modes[$0] == .curve }
        let targetFans = order.filter { modes[$0] == .target }

        var boostEvaluation = BoostEvaluation()
        if boostFans.isEmpty {
            boost.reset()
        } else {
            boostEvaluation = boost.evaluate(settings: policy.boost, powerSource: powerSource, temps: temps,
                                             fanIndices: boostFans, now: now)
        }

        var curveOutput = CurveOutput()
        if curveFans.isEmpty {
            curve.reset()
        } else {
            curveOutput = curve.evaluate(settings: policy.curve, temps: temps)
        }
        // Curve 0% = "nothing wanted": the fan eases to its minimum and is released. No output at
        // all = the curve's sensor is gone (or was never seen): its input is lost.
        let curveDemand: Double? = (curveOutput.percent ?? 0) > 0 ? curveOutput.percent : nil
        let curveLost = curveOutput.percent == nil

        var targetPercent: Double?
        if targetFans.isEmpty || sensorsLost {
            target.reset()
        } else {
            let goal = min(max(policy.targetTempC, Policy.targetTempRange.lowerBound), Policy.targetTempRange.upperBound)
            targetPercent = target.evaluate(targetC: goal.isFinite ? goal : Policy.defaultTargetTempC,
                                            settings: policy.target, temps: temps,
                                            maxPercent: emergency ? 100 : autoCap)
        }
        let targetDemand: Double? = (targetPercent ?? 0) > 0 ? targetPercent : nil
        let targetLost = targetPercent == nil

        // Supplementary demands, only while some fan is demand-driven.
        let anyDemandDriven = !(boostFans.isEmpty && curveFans.isEmpty && targetFans.isEmpty)
        var batteryPercent: Double?
        var feedforwardPercent: Double?
        var thermalOutput = ThermalOutput()
        if anyDemandDriven && !sensorsLost {
            let slope = batteryTrend.update(batteryC: temps.battery, sampledAt: temps.sampledAt, settings: policy.battery)
            batteryPercent = BatteryDemand.percent(batteryC: temps.battery, slopeCPerS: slope, settings: policy.battery)
            feedforwardPercent = feedforward.evaluate(powerW: powerW, settings: policy.feedforward, now: now)
            thermalOutput = thermal.evaluate(powerW: powerW, highestC: temps.highest, sampledAt: temps.sampledAt,
                                             settings: policy.powerFloor, now: now, gate: thermalGate)
        } else {
            feedforward.reset()
            thermal.reset()
            batteryTrend.reset()
        }
        let powerFloorPercent = thermalOutput.percent
        // Anti-windup for the next tick: the trim may move only where the thermal term decided a fan
        // and the result is not saturated in that direction.
        var nextGate = IntegralGate.frozen

        let manualTargets = Self.manualTargets(policy: policy, inputs: inputs,
                                               manualFans: order.filter { modes[$0] == .manual })

        // Pass 2: commands.
        var directives: [FanDirective] = []
        var drivers: [Int: DemandDriver] = [:]
        for index in order {
            guard let fan = inputs[index] else { continue }
            guard let mode = modes[index], var state = fanStates[index] else {
                // Monitor-only or unusable limits: never touched, nothing to send.
                directives.append(FanDirective(fanIndex: index, command: .auto, changed: false, shouldSend: false,
                                               mode: policy.fanPolicy(at: index).mode, goalRPM: nil,
                                               isRamping: false))
                continue
            }

            var command = FanCommand.auto
            var goal: Double?
            switch mode {
            case .auto:
                // A fan we hold is eased down to its minimum first, then released (see
                // `handBackSeconds`). In an emergency, or blind, the system's own control is the
                // better place for it right away.
                if state.follower.isFollowing, !emergency, !sensorsLost {
                    command = state.follower.handBack(limits: fan.limits, seconds: Self.handBackSeconds, now: now)
                    goal = state.follower.goalRPM
                } else {
                    state.follower.reset()
                    command = .auto
                }
            case .manual:
                // Explicit user choices: never capped, never released, but they ramp like the
                // other modes so a switch (Target 7800 -> Manual 4900) does not jump the fan.
                let wanted = manualTargets[index] ?? fan.limits.min
                command = state.follower.update(
                    demandPercent: RPMMath.percent(forRPM: wanted, limits: fan.limits), limits: fan.limits,
                    startRPM: Self.takeoverStartRPM(state: state, fan: fan),
                    parameters: explicitParameters, now: now, snapUp: emergency)
                goal = state.follower.goalRPM
            case .max:
                command = state.follower.update(
                    demandPercent: 100, limits: fan.limits,
                    startRPM: Self.takeoverStartRPM(state: state, fan: fan),
                    parameters: explicitParameters, now: now, snapUp: emergency)
                goal = state.follower.goalRPM
            case .boost, .curve, .target:
                if sensorsLost {
                    state.follower.reset()
                    command = .auto
                    drivers[index] = .lost
                } else if fan.idleStopped && !state.follower.isFollowing {
                    // macOS has this fan stopped at idle; the helper would refuse it. Wait until
                    // macOS spins it (even in an emergency). A fan we follow is never gated.
                    state.follower.reset()
                    command = .auto
                    drivers[index] = .idleStopped
                } else {
                    // The mode's own term, and whether its input is gone.
                    var term: (percent: Double, driver: DemandDriver)?
                    let lost: Bool
                    switch mode {
                    case .boost:
                        lost = boostEvaluation.lostFans.contains(index)
                        if let g = boostEvaluation.goals[index] { term = (g.percent, .boost(ruleID: g.ruleID)) }
                    case .curve:
                        lost = curveLost
                        if let p = curveDemand {
                            term = (p, .curve(source: policy.curve.source, tempC: curveOutput.smoothedTempC))
                        }
                    default:
                        lost = targetLost
                        if let p = targetDemand { term = (p, .target(tempC: target.smoothedTempC)) }
                    }

                    var demand: Double?
                    let driver: DemandDriver
                    if emergency {
                        // Full speed for every demand-driven fan, whatever its mode says.
                        demand = 100
                        driver = .emergency(tempC: temps.emergencyTemperature ?? configuration.emergencyThresholdC)
                    } else if lost {
                        // The mode's own input is gone: only the battery, with its own sensor, may
                        // still ask (see the type comment); otherwise back to the system.
                        if let b = batteryPercent, let c = temps.battery {
                            demand = min(b, autoCap)
                            driver = b > autoCap ? .ceiling(percent: autoCap) : .battery(tempC: c)
                        } else {
                            demand = nil
                            driver = .lost
                        }
                    } else if thermalOutput.danger {
                        demand = autoCap
                        driver = .danger(tempC: thermal.smoothedC ?? temps.highest ?? 0)
                    } else {
                        // The highest term wins; on a tie the mode's own term, then battery.
                        var best = term
                        if let b = batteryPercent, let c = temps.battery, b > (best?.percent ?? -1) {
                            best = (b, .battery(tempC: c))
                        }
                        if let f = feedforwardPercent, f > (best?.percent ?? -1) {
                            best = (f, .feedforward(watts: powerW ?? 0))
                        }
                        let others = best?.percent
                        if let p = powerFloorPercent, p > (best?.percent ?? -1) {
                            best = (p, .thermal(watts: thermalOutput.averageW ?? 0, tempC: thermalOutput.tempC))
                        }
                        var resolved: Double?
                        var resolvedDriver = DemandDriver.idle
                        if let best {
                            // Ceiling for automatic speed.
                            if best.percent > autoCap {
                                resolved = autoCap
                                resolvedDriver = .ceiling(percent: autoCap)
                            } else {
                                resolved = best.percent
                                resolvedDriver = best.driver
                            }
                        }
                        // On the adapter the hold floor is the least the fan gets: with nothing asking,
                        // and also under a term that asks for less.
                        let floored = holdsOnAdapter && (resolved ?? -1) < holdFloor
                        if floored {
                            resolved = holdFloor
                            resolvedDriver = .hold
                        }
                        if let candidate = thermalOutput.candidate, candidate >= (others ?? 0) {
                            // The thermal term decides (a 0 % candidate decides "nothing"). Under the
                            // floor its integral must not wind further down.
                            if candidate < min(autoCap, 100) { nextGate.up = true }
                            if candidate > 0, !floored { nextGate.down = true }
                        }
                        demand = resolved
                        driver = resolvedDriver
                    }
                    drivers[index] = driver
                    command = state.follower.update(
                        demandPercent: demand, limits: fan.limits,
                        startRPM: Self.takeoverStartRPM(state: state, fan: fan),
                        parameters: parameters, now: now, snapUp: emergency || (thermalOutput.danger && !lost),
                        // The adapter hold is a steady state, not a blip to wait out: a fan macOS is
                        // still spinning is taken before it can be idle-stopped.
                        skipEngageDelay: (powerFloorPercent != nil && !lost) || driver == .hold)
                    goal = state.follower.goalRPM
                }
            }

            let (changed, shouldSend) = decide(command: command, state: &state, now: now)
            fanStates[index] = state
            directives.append(FanDirective(fanIndex: index, command: command, changed: changed,
                                           shouldSend: shouldSend, mode: mode, goalRPM: goal,
                                           isRamping: state.follower.isRamping))
        }

        thermalGate = nextGate
        return ControllerOutput(directives: directives, emergency: emergency, sensorsLost: sensorsLost,
                                activeBoostRuleIDs: boostEvaluation.activeRuleIDs,
                                curvePercent: curveFans.isEmpty ? nil : curveOutput.percent,
                                batteryPercent: batteryPercent, feedforwardPercent: feedforwardPercent,
                                powerFloorPercent: powerFloorPercent, drivers: drivers)
    }

    /// Emergency with hysteresis: on at `emergencyThresholdC`, off only below `emergencyExitC`.
    /// No temperature at all ends it (the blind path takes over).
    private mutating func updateEmergency(_ temp: Double?) -> Bool {
        guard let temp else {
            emergencyActive = false
            return false
        }
        if emergencyActive {
            if temp < configuration.emergencyExitC { emergencyActive = false }
        } else if temp >= configuration.emergencyThresholdC {
            emergencyActive = true
        }
        return emergencyActive
    }

    // MARK: Helpers

    private func decide(command: FanCommand, state: inout FanState, now: TimeInterval) -> (changed: Bool, shouldSend: Bool) {
        let changed: Bool
        if state.forceResend {
            changed = true
        } else {
            switch (state.lastSent, command) {
            case (.auto, .auto): changed = false
            case (.rpm(let old), .rpm(let new)): changed = abs(new - old) >= configuration.minChangeRPM
            default: changed = true
            }
        }
        var shouldSend = changed
        if !shouldSend, case .rpm = command, let at = state.lastSentAt,
           now - at >= configuration.refreshIntervalSeconds {
            shouldSend = true
        }
        if shouldSend {
            state.lastSent = command
            state.lastSentAt = now
            state.forceResend = false
        }
        return (changed, shouldSend)
    }

    /// Where a ramp begins when a fan is taken over: the speed we last commanded if we already
    /// own it (manual -> boost), else the speed it has now but never below its minimum, so a fan
    /// the system is already running fast is not first dropped to the minimum.
    private static func takeoverStartRPM(state: FanState, fan: FanInput) -> Double {
        if case .rpm(let last) = state.lastSent { return last }
        if let actual = fan.actualRPM, actual.isFinite { return Swift.max(fan.limits.min, actual) }
        return fan.limits.min
    }

    /// Manual targets in whole RPM, with linking applied.
    ///
    /// Linked fans follow the lowest-index manual fan. A fan whose own stored value already sits
    /// where the link would put it (within the rounding of the two conversions) keeps its own
    /// value: otherwise dragging the right-hand slider to 3000 would come back as 2999 after the
    /// round trip through the left fan's rounded value.
    private static func manualTargets(policy: Policy, inputs: [Int: FanInput], manualFans: [Int]) -> [Int: Double] {
        var targets: [Int: Double] = [:]
        for index in manualFans {
            guard let fan = inputs[index] else { continue }
            targets[index] = policy.fanPolicy(at: index).manualTargetRPM(limits: fan.limits)
        }
        if policy.linkFans, let leader = manualFans.first, let leaderTarget = targets[leader],
           let leaderInput = inputs[leader] {
            for index in manualFans.dropFirst() {
                guard let fan = inputs[index], let own = targets[index] else { continue }
                let linked = RPMMath.linkedRPM(leaderTarget, from: leaderInput.limits, to: fan.limits)
                let tolerance = 1 + 0.5 * Swift.max(1, fan.limits.span / leaderInput.limits.span)
                targets[index] = abs(own - linked) <= tolerance ? own : linked
            }
        }
        return targets
    }
}
