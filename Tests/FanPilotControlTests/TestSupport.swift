import Foundation
import XCTest
import FanPilotKit
@testable import FanPilotControl

/// The two fans of a Mac17,8 (measured on an M5 Pro MacBook Pro): different maxima on purpose, so every mapping
/// test exercises the normalized-position logic.
enum TestFans {
    static let left = FanInfo(index: 0, name: "Left Side", minRPM: 1350, maxRPM: 5349,
                              backend: .appleSiliconMd(modeKey: "F0md"))
    static let right = FanInfo(index: 1, name: "Right Side", minRPM: 1350, maxRPM: 5777,
                               backend: .appleSiliconMd(modeKey: "F1md"))
    static let both = [left, right]

    static var leftLimits: FanLimits { FanLimits(left) }
    static var rightLimits: FanLimits { FanLimits(right) }

    static func inputs(actual: Double? = nil) -> [FanInput] {
        both.map { FanInput(info: $0, actualRPM: actual) }
    }
}

/// Deterministic pseudo-random numbers (SplitMix64) so fuzz failures reproduce.
struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

func makeRule(_ limit: Double, _ percent: Int, fan: Int? = nil, source: PowerSource = .adapter,
              sensor: SensorSelector = .highestCPU, enabled: Bool = true, id: UUID = UUID()) -> BoostRule {
    BoostRule(id: id, enabled: enabled, sensor: sensor, limitC: limit, percent: percent,
              fanIndex: fan, powerSource: source)
}

/// Boost settings with the original fast timing (6 s up, 20 s down, 10 s release, no engage delay)
/// most tests were written against. The shipped defaults are slower (`BoostSettings()`), and the
/// tests that are about them say so.
func makeBoost(_ rules: [BoostRule], hysteresis: Double = 3, hold: Double = 15, usePercent: Bool = true,
               up: Double = 6, down: Double = 20, release: Double = 10, engage: Double = 0) -> BoostSettings {
    BoostSettings(rules: rules, hysteresisC: hysteresis, minHoldSeconds: hold, rampUpSeconds: up,
                  rampDownSeconds: down, releaseDelaySeconds: release, usePercent: usePercent,
                  engageDelaySeconds: engage)
}

/// `makeBoost` with the default rules.
let fastBoost = makeBoost(BoostSettings.defaultRules)

func temp(_ celsius: Double, at time: TimeInterval = 0) -> TemperatureInputs {
    .uniform(celsius, sampledAt: time)
}

/// Runs a controller tick by tick with one-second resolution.
struct Harness {
    var controller = FanController()
    var policy: Policy
    var fans: [FanInput]
    var powerSource = PowerSource.adapter
    /// Hottest battery sensor and SoC power fed to every step (nil: not available).
    var batteryC: Double?
    var powerW: Double?
    var now: TimeInterval = 0

    /// `legacy`: the policy as it behaved before the hold floor (a fan with no demand is released on the
    /// adapter too). Tests of the hold itself pass `legacy: false`.
    init(policy: Policy, fans: [FanInput] = TestFans.inputs(), legacy: Bool = true) {
        self.policy = policy
        if legacy { self.policy.hold.onAdapter = false }
        self.fans = fans
    }

    /// Advances to absolute time `t` and updates with a temperature that is sampled at `t`.
    @discardableResult
    mutating func step(to t: TimeInterval, temp celsius: Double?) -> ControllerOutput {
        now = t
        var temps = celsius.map { TemperatureInputs.uniform($0, sampledAt: t) } ?? .none
        if let batteryC {
            temps.sampledAt = t
            temps.battery = batteryC
        }
        return controller.update(policy: policy, fans: fans, temps: temps, powerSource: powerSource,
                                 powerW: powerW, now: t)
    }

    /// Manual and Max ramp like every other mode (6 s up by default): runs the ticks at -12...-1 s
    /// and returns the output at t = 0, where the fans have reached their goal and hold it.
    @discardableResult
    mutating func settled(temp celsius: Double?) -> ControllerOutput {
        for t in -12..<0 { step(to: Double(t), temp: celsius) }
        return step(to: 0, temp: celsius)
    }

    @discardableResult
    mutating func step(to t: TimeInterval, temps: TemperatureInputs) -> ControllerOutput {
        now = t
        return controller.update(policy: policy, fans: fans, temps: temps, powerSource: powerSource,
                                 powerW: powerW, now: t)
    }
}

func policy(mode: ControlMode, boost: BoostSettings = fastBoost, fanCount: Int = 2,
            linkFans: Bool = true) -> Policy {
    var p = Policy(linkFans: linkFans, boost: boost)
    p.setMode(mode, fanCount: fanCount)
    return p
}
