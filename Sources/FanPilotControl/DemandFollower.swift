import Foundation
import FanPilotKit

/// Turns a fan-speed *demand* (a percent, or none) into commands: take the fan over, ramp it,
/// and give it back to the system when nobody wants it any more.
///
/// Shared by Boost, Curve and Target (and, with no engage delay, Manual and Max). Lifecycle
/// (docs/SPEC.md 5.3 step 3):
/// 1. `released`: the fan belongs to the system. A demand takes it over once it has been present
///    continuously for `engageDelaySeconds` (at once with `snapUp`), starting the ramp at the speed
///    the fan currently has.
/// 2. `following`: the goal is `min + pct * (max - min)`. With no demand the goal is the minimum.
///    A demand within `goalDeadbandPercent` of the one being followed keeps the old goal. Rises take
///    `rampUpSeconds`; falls glide at a constant rate, `rampDownSeconds` for the whole range.
/// 3. Once the ramp has reached the minimum AND `releaseDelaySeconds` have passed since the
///    demand disappeared (and since the ramp finished), the fan is released: `.auto`.
///
/// `handBack` is the short way out when the user picks System control: down to the minimum in a
/// few seconds, then released.
public struct DemandFollower: Equatable, Sendable {
    public struct Parameters: Equatable, Sendable {
        public var rampUpSeconds: Double
        /// Time a fall across the whole `[min, max]` range takes; shorter falls take proportionally less.
        public var rampDownSeconds: Double
        public var releaseDelaySeconds: Double
        /// How long a demand must last before a released fan is taken over (0: at once).
        public var engageDelaySeconds: Double
        /// A demand closer than this (percent of the range) to the followed one is ignored.
        public var goalDeadbandPercent: Double

        public init(rampUpSeconds: Double = 6, rampDownSeconds: Double = 20, releaseDelaySeconds: Double = 10,
                    engageDelaySeconds: Double = 0, goalDeadbandPercent: Double = 0) {
            self.rampUpSeconds = rampUpSeconds
            self.rampDownSeconds = rampDownSeconds
            self.releaseDelaySeconds = releaseDelaySeconds
            self.engageDelaySeconds = engageDelaySeconds
            self.goalDeadbandPercent = goalDeadbandPercent
        }

        public init(_ boost: BoostSettings) {
            self.init(rampUpSeconds: boost.rampUpSeconds, rampDownSeconds: boost.rampDownSeconds,
                      releaseDelaySeconds: boost.releaseDelaySeconds, engageDelaySeconds: boost.engageDelaySeconds,
                      goalDeadbandPercent: boost.goalDeadbandPercent)
        }
    }

    public enum Phase: Equatable, Sendable {
        case released
        case following
    }

    public private(set) var phase: Phase = .released
    /// Speed the ramp is heading to while following.
    public private(set) var goalRPM: Double?
    private var limiter = RampLimiter()
    private var noDemandSince: TimeInterval?
    /// While released: since when a demand has been present without a break.
    private var demandSince: TimeInterval?
    private var handingBack = false
    /// The demand the current goal was set from (after the deadband).
    private var followedPercent: Double?

    public init() {}

    public var isFollowing: Bool { phase == .following }
    public var isRamping: Bool { phase == .following && limiter.isRamping }
    /// Released, with a demand present that has not lasted `engageDelaySeconds` yet.
    public var isWaitingToEngage: Bool { phase == .released && demandSince != nil }

    /// Gives up ownership without any ramp (lost sensors, emergency hand-back, wake from sleep).
    public mutating func reset() {
        self = DemandFollower()
    }

    /// - Parameters:
    ///   - demandPercent: 0...100 of the fan's range, or nil when nothing wants the fan faster.
    ///     A demand of 0 holds the fan at its minimum; only nil can lead back to auto.
    ///   - startRPM: speed to start the ramp from when taking the fan over.
    ///   - snapUp: emergency bypass: a higher goal is reached immediately and the engage delay is
    ///     skipped.
    ///   - skipEngageDelay: take the fan over at once, without the other snapUp effects.
    public mutating func update(demandPercent: Double?, limits: FanLimits, startRPM: Double,
                                parameters: Parameters, now: TimeInterval, snapUp: Bool = false,
                                skipEngageDelay: Bool = false) -> FanCommand {
        guard limits.isUsable else {
            reset()
            return .auto
        }
        handingBack = false

        if phase == .released {
            guard demandPercent != nil else {
                demandSince = nil
                return .auto
            }
            if demandSince == nil || now < demandSince! { demandSince = now }
            let waited = now - (demandSince ?? now)
            let delay = parameters.engageDelaySeconds.isFinite ? Swift.max(parameters.engageDelaySeconds, 0) : 0
            if !snapUp, !skipEngageDelay, waited < delay { return .auto }
            limiter.reset(to: RPMMath.clamp(startRPM, to: limits), now: now)
            phase = .following
            noDemandSince = nil
            demandSince = nil
        }

        let goal: Double
        if var percent = demandPercent {
            // Routine jitter keeps the old goal; the ends of the range and a snap always pass.
            let band = parameters.goalDeadbandPercent.isFinite ? Swift.max(parameters.goalDeadbandPercent, 0) : 0
            if let followed = followedPercent, !snapUp, abs(percent - followed) < band,
               percent > 0, percent < 100 {
                percent = followed
            }
            followedPercent = percent
            goal = RPMMath.rpm(forPercent: percent, limits: limits)
            noDemandSince = nil
        } else {
            followedPercent = nil
            goal = limits.min
            if noDemandSince == nil { noDemandSince = now }
        }
        goalRPM = goal

        let current = limiter.update(goal: goal, upSeconds: parameters.rampUpSeconds,
                                     downSeconds: parameters.rampDownSeconds, now: now, snapUp: snapUp,
                                     downFullScale: limits.span)

        if demandPercent == nil, !limiter.isRamping, current <= limits.min {
            let idleSince = Swift.max(noDemandSince ?? now, limiter.settledAt ?? now)
            if now - idleSince >= parameters.releaseDelaySeconds {
                reset()
                return .auto
            }
        }
        return .rpm(RPMMath.validated(current, limits: limits))
    }

    /// Eases a fan we hold down to its minimum over `seconds`, then releases it. The first call
    /// restarts the ramp from wherever the fan is, so a slow ramp-down already in progress (60 s by
    /// default) does not stretch the hand-back. A released follower stays released.
    public mutating func handBack(limits: FanLimits, seconds: Double, now: TimeInterval) -> FanCommand {
        guard phase == .following, limits.isUsable, limiter.current != nil else {
            reset()
            return .auto
        }
        if !handingBack {
            handingBack = true
            // Advance the running ramp to `now`, then start a fresh one from there.
            let here = limiter.update(goal: limiter.goal ?? limits.min, upSeconds: 1, downSeconds: 1, now: now)
            limiter.reset(to: here, now: now)
        }
        goalRPM = limits.min
        let current = limiter.update(goal: limits.min, upSeconds: 1, downSeconds: seconds, now: now)
        // Release on the tick after the minimum was sent, so the last target the fan saw from us is
        // the minimum (which is also where macOS starts after a release).
        if !limiter.isRamping, current <= limits.min, now > (limiter.settledAt ?? now) {
            reset()
            return .auto
        }
        return .rpm(RPMMath.validated(current, limits: limits))
    }
}
