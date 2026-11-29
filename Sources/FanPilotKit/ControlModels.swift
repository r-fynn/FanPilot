import Foundation

// Control policy models (docs/SPEC.md 5.1, 5.3, 5.4). Pure data: the engines that interpret them
// live in FanPilotControl. Everything decodes tolerantly (missing or malformed keys take defaults).

/// What the user wants the fans to do.
public enum ControlMode: String, Codable, CaseIterable, Sendable {
    /// System control: the fans are released to macOS.
    case auto
    /// A fixed speed chosen with the slider.
    case manual
    /// Full speed.
    case max
    /// Temperature rules (Auto Boost).
    case boost
    /// Temperature curve.
    case curve
    /// Hold a temperature: the speed is adjusted continuously to the least that keeps it there.
    case target

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .manual: return "Manual"
        case .max: return "Max"
        case .boost: return "Boost"
        case .curve: return "Curve"
        case .target: return "Target"
        }
    }

    /// True for modes where FanPilot writes a target (everything except `auto`).
    public var takesControl: Bool { self != .auto }
}

/// Which battery/AC rule set is active.
public enum PowerSource: String, Codable, CaseIterable, Sendable {
    case adapter
    case battery
}

/// Unit the manual slider is shown and stored in.
public enum ManualUnit: String, Codable, CaseIterable, Sendable {
    case rpm
    case percent
}

/// Per-fan control choice.
public struct FanPolicy: Codable, Equatable, Hashable, Sendable {
    public var mode: ControlMode
    /// Manual target in RPM; used when `manualUnit == .rpm`. 0 means "not set yet": use the fan minimum.
    public var manualRPM: Int
    /// Manual target as 0...100 percent of the fan's `[min, max]` range; used when `manualUnit == .percent`.
    public var manualPercent: Double
    public var manualUnit: ManualUnit

    public init(mode: ControlMode = .auto, manualRPM: Int = 0, manualPercent: Double = 0,
                manualUnit: ManualUnit = .rpm) {
        self.mode = mode
        self.manualRPM = manualRPM
        self.manualPercent = manualPercent
        self.manualUnit = manualUnit
    }

    private enum CodingKeys: String, CodingKey { case mode, manualRPM, manualPercent, manualUnit }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(mode: c.value(.mode, default: .auto),
                  manualRPM: c.value(.manualRPM, default: 0),
                  manualPercent: c.value(.manualPercent, default: 0),
                  manualUnit: c.value(.manualUnit, default: .rpm))
    }

    public func normalized() -> FanPolicy {
        var copy = self
        copy.manualRPM = max(0, min(copy.manualRPM, Int(Constants.rpmSanityCeiling)))
        copy.manualPercent = sanitized(copy.manualPercent, in: 0...100, fallback: 0)
        return copy
    }
}

/// One Auto Boost rule: "boost fans to `percent` when `sensor` is above `limitC`".
public struct BoostRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var enabled: Bool
    public var sensor: SensorSelector
    /// Trigger threshold in Celsius; the rule fires strictly above it.
    public var limitC: Double
    /// 0...100; fan speed as a fraction of `[min, max]`. Ignored (treated as 100) when
    /// `BoostSettings.usePercent` is false.
    public var percent: Int
    /// 0-based fan the rule applies to; nil applies it to every fan. (SPEC 5.3 writes "0 = all";
    /// an optional avoids colliding with fan number 0.)
    public var fanIndex: Int?
    public var powerSource: PowerSource

    public init(id: UUID = UUID(), enabled: Bool = true, sensor: SensorSelector = .highestCPU,
                limitC: Double = 70, percent: Int = 100, fanIndex: Int? = nil,
                powerSource: PowerSource = .adapter) {
        self.id = id
        self.enabled = enabled
        self.sensor = sensor
        self.limitC = limitC
        self.percent = percent
        self.fanIndex = fanIndex
        self.powerSource = powerSource
    }

    private enum CodingKeys: String, CodingKey { case id, enabled, sensor, limitC, percent, fanIndex, powerSource }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: c.value(.id, default: UUID()),
                  enabled: c.value(.enabled, default: true),
                  sensor: c.value(.sensor, default: .highestCPU),
                  limitC: c.value(.limitC, default: 70),
                  percent: c.value(.percent, default: 100),
                  fanIndex: try? c.decodeIfPresent(Int.self, forKey: .fanIndex),
                  powerSource: c.value(.powerSource, default: .adapter))
    }

    public func normalized() -> BoostRule {
        var copy = self
        copy.limitC = sanitized(copy.limitC, in: 0...130, fallback: 70)
        copy.percent = max(0, min(copy.percent, 100))
        if let fan = copy.fanIndex, !(0...Constants.maxFanIndex).contains(fan) { copy.fanIndex = nil }
        return copy
    }
}

/// Auto Boost configuration: the rules plus the engine tuning (SPEC 5.3).
public struct BoostSettings: Codable, Equatable, Hashable, Sendable {
    /// Rules of both power sources; `rules(for:)` filters by `powerSource`.
    public var rules: [BoostRule]
    /// A fired rule stays active while temperature is above `limit - hysteresisC`.
    public var hysteresisC: Double
    /// ... and for at least this long after it fired.
    public var minHoldSeconds: Double
    /// Ramp duration when the goal speed rises.
    public var rampUpSeconds: Double
    /// Time a fall across the whole fan range takes; a smaller fall takes proportionally less (a
    /// steady glide in RPM per second, not a fixed duration).
    public var rampDownSeconds: Double
    /// After the ramp reaches the minimum and no rule is active for this long, fans return to auto.
    public var releaseDelaySeconds: Double
    /// True: rules use their percent ("Auto Boost"). False: any firing rule means 100% ("Auto Max").
    public var usePercent: Bool
    /// A fan in system control is taken over only once some demand (mode, battery or feedforward)
    /// has asked for it continuously this long. Bursts shorter than this (a compile, a page load,
    /// the first tokens of an LLM reply) can stay with the system, which handles them quietly; taking a
    /// fan for a few seconds and handing it back costs the ~3 s minimum-speed dip macOS makes on
    /// every release. Fans already held are not affected, and an emergency bypasses it.
    public var engageDelaySeconds: Double
    /// Boost, Curve and Target: a new demand closer than this (percent of the fan range) to the one
    /// being followed is ignored, so routine jitter does not start a stream of tiny ramps.
    public var goalDeadbandPercent: Double

    /// Defaults favour cooling that is already running when the load arrives: a quick ramp up, no
    /// wait before taking a fan over, and a glide down (45 s across the full range) without holds.
    public static let defaultRampUpSeconds: Double = 3
    public static let defaultRampDownSeconds: Double = 45
    public static let defaultGoalDeadbandPercent: Double = 1.5
    public static let defaultReleaseDelaySeconds: Double = 90
    public static let defaultEngageDelaySeconds: Double = 0
    public static let engageDelayRange: ClosedRange<Double> = 0...120

    public init(rules: [BoostRule] = BoostSettings.defaultRules,
                hysteresisC: Double = 3, minHoldSeconds: Double = 15,
                rampUpSeconds: Double = BoostSettings.defaultRampUpSeconds,
                rampDownSeconds: Double = BoostSettings.defaultRampDownSeconds,
                releaseDelaySeconds: Double = BoostSettings.defaultReleaseDelaySeconds,
                usePercent: Bool = true,
                engageDelaySeconds: Double = BoostSettings.defaultEngageDelaySeconds,
                goalDeadbandPercent: Double = BoostSettings.defaultGoalDeadbandPercent) {
        self.rules = rules
        self.hysteresisC = hysteresisC
        self.minHoldSeconds = minHoldSeconds
        self.rampUpSeconds = rampUpSeconds
        self.rampDownSeconds = rampDownSeconds
        self.releaseDelaySeconds = releaseDelaySeconds
        self.usePercent = usePercent
        self.engageDelaySeconds = engageDelaySeconds
        self.goalDeadbandPercent = goalDeadbandPercent
    }

    /// Rules for the given power source, in order (order breaks ties between equal percents).
    public func rules(for source: PowerSource) -> [BoostRule] {
        rules.filter { $0.powerSource == source }
    }

    /// FanPilot's defaults for Highest CPU: 35% at 58 C, 65% at 70 C, 100% at 82 C, for both power
    /// sources. Tuned for the M5 Pro where the system keeps fans off up to about 70 C (SPEC 5.3);
    /// to be refined on hardware. Ids are fixed so default settings compare equal across launches.
    public static let defaultRules: [BoostRule] = {
        let steps: [(limit: Double, percent: Int)] = [(58, 35), (70, 65), (82, 100)]
        var rules: [BoostRule] = []
        for (source, tag) in [(PowerSource.adapter, "A"), (PowerSource.battery, "B")] {
            for (i, step) in steps.enumerated() {
                rules.append(BoostRule(
                    id: UUID(uuidString: "FA11F170-0000-4000-8000-0000000000\(tag)\(i + 1)")!,
                    sensor: .highestCPU, limitC: step.limit, percent: step.percent,
                    fanIndex: nil, powerSource: source))
            }
        }
        return rules
    }()

    private enum CodingKeys: String, CodingKey {
        case rules, hysteresisC, minHoldSeconds, rampUpSeconds, rampDownSeconds, releaseDelaySeconds, usePercent
        case engageDelaySeconds, goalDeadbandPercent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Decode rules one by one so a single corrupt rule does not discard the rest.
        var rules: [BoostRule]
        if var list = try? c.nestedUnkeyedContainer(forKey: .rules) {
            rules = []
            while !list.isAtEnd {
                if let rule = try? list.decode(BoostRule.self) {
                    rules.append(rule)
                } else {
                    _ = try? list.decode(DiscardedValue.self)    // advance past the bad element
                }
            }
        } else {
            rules = BoostSettings.defaultRules
        }
        self.init(rules: rules,
                  hysteresisC: c.value(.hysteresisC, default: 3),
                  minHoldSeconds: c.value(.minHoldSeconds, default: 15),
                  rampUpSeconds: c.value(.rampUpSeconds, default: Self.defaultRampUpSeconds),
                  rampDownSeconds: c.value(.rampDownSeconds, default: Self.defaultRampDownSeconds),
                  releaseDelaySeconds: c.value(.releaseDelaySeconds, default: Self.defaultReleaseDelaySeconds),
                  usePercent: c.value(.usePercent, default: true),
                  engageDelaySeconds: c.value(.engageDelaySeconds, default: Self.defaultEngageDelaySeconds),
                  goalDeadbandPercent: c.value(.goalDeadbandPercent, default: Self.defaultGoalDeadbandPercent))
    }

    public func normalized() -> BoostSettings {
        var copy = self
        copy.rules = copy.rules.map { $0.normalized() }
        copy.hysteresisC = sanitized(copy.hysteresisC, in: 0...20, fallback: 3)
        copy.minHoldSeconds = sanitized(copy.minHoldSeconds, in: 0...300, fallback: 15)
        copy.rampUpSeconds = sanitized(copy.rampUpSeconds, in: 1...120, fallback: Self.defaultRampUpSeconds)
        copy.rampDownSeconds = sanitized(copy.rampDownSeconds, in: 1...120, fallback: Self.defaultRampDownSeconds)
        copy.releaseDelaySeconds = sanitized(copy.releaseDelaySeconds, in: 0...300,
                                             fallback: Self.defaultReleaseDelaySeconds)
        copy.engageDelaySeconds = sanitized(copy.engageDelaySeconds, in: Self.engageDelayRange,
                                            fallback: Self.defaultEngageDelaySeconds)
        copy.goalDeadbandPercent = sanitized(copy.goalDeadbandPercent, in: 0...10,
                                             fallback: Self.defaultGoalDeadbandPercent)
        return copy
    }
}

/// One point of the power baseline: SoC power (watts) -> percent of the fan range.
public struct PowerPoint: Codable, Equatable, Hashable, Sendable {
    public var watts: Double
    public var percent: Double

    public init(watts: Double, percent: Double) {
        self.watts = watts
        self.percent = percent
    }

    private enum CodingKeys: String, CodingKey { case watts, percent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(watts: try c.decode(Double.self, forKey: .watts), percent: try c.decode(Double.self, forKey: .percent))
    }
}

/// Smart Cooling's thermal term (JSON key `powerFloor`, kept for compatibility).
///
/// - Baseline: the fan speed the sustained SoC power needs, from `points` (linear between points,
///   0 below the first, flat above the last) applied to an exponential average of the power
///   (`tauS`). Measured on an M4 Pro (bench map, 2026-11-28): at full fans the hot set settles near
///   41.5 + 1.58 x SoC W, at 50 % duty / ~17 W fans 40/70/100 % give 81/74/68.5 C; the defaults
///   follow that map so the baseline alone lands near the target.
/// - Trim: a bounded PI correction on the chip's `highest` temperature towards `targetC`, added to
///   the baseline (`trimMinPercent...trimMaxPercent`). The input is smoothed (`emaAlpha`) and only
///   lets the trim fall once the temperature has dropped `fallHysteresisC` below its recent peak.
/// - Danger: with the smoothed `highest` at or above `dangerC` and still rising (least-squares slope
///   over `dangerWindowSeconds` above `dangerMinSlopeCPerS`), full speed at once. `dangerC` 0
///   disables it.
///
/// A policy stored before this shape (no `points`) used the old 0 -> 100 % power floor with a long
/// hold; its tuning means nothing here, so only `enabled` is carried over.
public struct PowerFloorSettings: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    /// Time constant of the SoC power average, seconds.
    public var tauS: Double
    public var points: [PowerPoint]
    /// Chip temperature (`TemperatureInputs.highest`) the trim steers towards.
    public var targetC: Double
    /// Trim percent per degree above the target.
    public var proportionalGain: Double
    /// Trim percent per degree-second above the target.
    public var integralGain: Double
    /// Bounds of the trim (percent of the fan range added to the baseline).
    public var trimMinPercent: Double
    public var trimMaxPercent: Double
    /// Moving-average factor on the trim's temperature input (0 < alpha <= 1), one step per sample.
    public var emaAlpha: Double
    /// The trim's temperature only falls once the reading is this far below its recent peak.
    public var fallHysteresisC: Double
    public var dangerC: Double
    public var dangerWindowSeconds: Double
    public var dangerMinSlopeCPerS: Double

    public static let defaultTauS: Double = 20
    public static let defaultPoints: [PowerPoint] = [
        PowerPoint(watts: 6, percent: 0),
        PowerPoint(watts: 10, percent: 40),
        PowerPoint(watts: 17, percent: 70),
        PowerPoint(watts: 21, percent: 100),
    ]
    public static let defaultTargetC: Double = 75
    public static let defaultProportionalGain: Double = 4
    public static let defaultIntegralGain: Double = 0.02
    public static let defaultTrimMinPercent: Double = -20
    public static let defaultTrimMaxPercent: Double = 40
    public static let defaultEmaAlpha: Double = 0.3
    public static let defaultFallHysteresisC: Double = 1.5
    public static let defaultDangerC: Double = 78
    public static let defaultDangerWindowSeconds: Double = 5
    public static let defaultDangerMinSlopeCPerS: Double = 0.05
    public static let targetRange: ClosedRange<Double> = 50...95

    public init(enabled: Bool = true, tauS: Double = PowerFloorSettings.defaultTauS,
                points: [PowerPoint] = PowerFloorSettings.defaultPoints,
                targetC: Double = PowerFloorSettings.defaultTargetC,
                proportionalGain: Double = PowerFloorSettings.defaultProportionalGain,
                integralGain: Double = PowerFloorSettings.defaultIntegralGain,
                trimMinPercent: Double = PowerFloorSettings.defaultTrimMinPercent,
                trimMaxPercent: Double = PowerFloorSettings.defaultTrimMaxPercent,
                emaAlpha: Double = PowerFloorSettings.defaultEmaAlpha,
                fallHysteresisC: Double = PowerFloorSettings.defaultFallHysteresisC,
                dangerC: Double = PowerFloorSettings.defaultDangerC,
                dangerWindowSeconds: Double = PowerFloorSettings.defaultDangerWindowSeconds,
                dangerMinSlopeCPerS: Double = PowerFloorSettings.defaultDangerMinSlopeCPerS) {
        self.enabled = enabled
        self.tauS = tauS
        self.points = points
        self.targetC = targetC
        self.proportionalGain = proportionalGain
        self.integralGain = integralGain
        self.trimMinPercent = trimMinPercent
        self.trimMaxPercent = trimMaxPercent
        self.emaAlpha = emaAlpha
        self.fallHysteresisC = fallHysteresisC
        self.dangerC = dangerC
        self.dangerWindowSeconds = dangerWindowSeconds
        self.dangerMinSlopeCPerS = dangerMinSlopeCPerS
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, tauS, points, targetC, proportionalGain, integralGain, trimMinPercent, trimMaxPercent
        case emaAlpha, fallHysteresisC, dangerC, dangerWindowSeconds, dangerMinSlopeCPerS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let enabled = c.value(.enabled, default: true)
        guard c.contains(.points) else {
            self.init(enabled: enabled)             // the old power floor: only the switch carries over
            return
        }
        let d = PowerFloorSettings()
        self.init(enabled: enabled,
                  tauS: c.value(.tauS, default: d.tauS),
                  points: c.value(.points, default: d.points),
                  targetC: c.value(.targetC, default: d.targetC),
                  proportionalGain: c.value(.proportionalGain, default: d.proportionalGain),
                  integralGain: c.value(.integralGain, default: d.integralGain),
                  trimMinPercent: c.value(.trimMinPercent, default: d.trimMinPercent),
                  trimMaxPercent: c.value(.trimMaxPercent, default: d.trimMaxPercent),
                  emaAlpha: c.value(.emaAlpha, default: d.emaAlpha),
                  fallHysteresisC: c.value(.fallHysteresisC, default: d.fallHysteresisC),
                  dangerC: c.value(.dangerC, default: d.dangerC),
                  dangerWindowSeconds: c.value(.dangerWindowSeconds, default: d.dangerWindowSeconds),
                  dangerMinSlopeCPerS: c.value(.dangerMinSlopeCPerS, default: d.dangerMinSlopeCPerS))
    }

    /// Points sorted by watts (stable for equal watts).
    public var sortedPoints: [PowerPoint] {
        points.enumerated().sorted { ($0.element.watts, $0.offset) < ($1.element.watts, $1.offset) }.map(\.element)
    }

    public func normalized() -> PowerFloorSettings {
        var copy = self
        copy.tauS = sanitized(copy.tauS, in: 1...120, fallback: Self.defaultTauS)
        copy.points = copy.points
            .filter { $0.watts.isFinite && $0.percent.isFinite }
            .map { PowerPoint(watts: min(max($0.watts, 0), 100), percent: min(max($0.percent, 0), 100)) }
        if copy.points.isEmpty { copy.points = Self.defaultPoints }
        copy.points = copy.sortedPoints
        copy.targetC = sanitized(copy.targetC, in: Self.targetRange, fallback: Self.defaultTargetC)
        copy.proportionalGain = sanitized(copy.proportionalGain, in: 0...20, fallback: Self.defaultProportionalGain)
        copy.integralGain = sanitized(copy.integralGain, in: 0...1, fallback: Self.defaultIntegralGain)
        copy.trimMinPercent = sanitized(copy.trimMinPercent, in: -100...0, fallback: Self.defaultTrimMinPercent)
        copy.trimMaxPercent = sanitized(copy.trimMaxPercent, in: 0...100, fallback: Self.defaultTrimMaxPercent)
        copy.emaAlpha = sanitized(copy.emaAlpha, in: 0.05...1, fallback: Self.defaultEmaAlpha)
        copy.fallHysteresisC = sanitized(copy.fallHysteresisC, in: 0...10, fallback: Self.defaultFallHysteresisC)
        copy.dangerC = sanitized(copy.dangerC, in: 0...105, fallback: Self.defaultDangerC)
        copy.dangerWindowSeconds = sanitized(copy.dangerWindowSeconds, in: 2...30, fallback: Self.defaultDangerWindowSeconds)
        copy.dangerMinSlopeCPerS = sanitized(copy.dangerMinSlopeCPerS, in: 0...2, fallback: Self.defaultDangerMinSlopeCPerS)
        return copy
    }
}

/// On the power adapter, a demand-driven fan with no demand idles at `floorPercent` instead of being released.
public struct HoldSettings: Codable, Equatable, Hashable, Sendable {
    public var onAdapter: Bool
    /// Percent of the fan range; 0 = fan minimum RPM.
    public var floorPercent: Double

    public init(onAdapter: Bool = true, floorPercent: Double = 0) {
        self.onAdapter = onAdapter
        self.floorPercent = floorPercent
    }

    private enum CodingKeys: String, CodingKey {
        case onAdapter, floorPercent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(onAdapter: c.value(.onAdapter, default: true),
                  floorPercent: c.value(.floorPercent, default: 0))
    }

    public func normalized() -> HoldSettings {
        var copy = self
        copy.floorPercent = sanitized(copy.floorPercent, in: 0...60, fallback: 0)
        return copy
    }
}

/// Accepts and ignores any JSON value; used to step over a corrupt array element.
private struct DiscardedValue: Decodable {
    init(from decoder: Decoder) throws {}
}

/// One point of the fan curve.
public struct CurvePoint: Codable, Equatable, Hashable, Sendable {
    public var tempC: Double
    /// 0...100, fraction of the fan's `[min, max]` range.
    public var percent: Double

    public init(tempC: Double, percent: Double) {
        self.tempC = tempC
        self.percent = percent
    }

    private enum CodingKeys: String, CodingKey { case tempC, percent }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tempC: try c.decode(Double.self, forKey: .tempC),
                  percent: try c.decode(Double.self, forKey: .percent))
    }
}

/// Curve mode configuration (SPEC 5.4).
public struct CurveSettings: Codable, Equatable, Hashable, Sendable {
    public var source: SensorSelector
    /// Points; interpreted sorted by temperature, linear between points, 0 % below the first point
    /// and flat above the last: below the curve nothing is asked for.
    public var points: [CurvePoint]
    /// Exponential moving average factor applied to the input temperature (0 < alpha <= 1).
    public var emaAlpha: Double
    /// Output falls only once the temperature is this far below the temperature of the current level.
    public var fallHysteresisC: Double

    /// A temperature backstop for Smart Cooling, whose thermal term (`PowerFloorSettings`) does the
    /// everyday work: nothing below 50 C, full speed at 78 C on the chip's hottest sensor.
    public static let defaultPoints: [CurvePoint] = [
        CurvePoint(tempC: 50, percent: 0),
        CurvePoint(tempC: 60, percent: 40),
        CurvePoint(tempC: 70, percent: 70),
        CurvePoint(tempC: 78, percent: 100),
    ]
    public static let defaultSource: SensorSelector = .highest
    public static let defaultFallHysteresisC: Double = 1.5

    public init(source: SensorSelector = CurveSettings.defaultSource, points: [CurvePoint] = CurveSettings.defaultPoints,
                emaAlpha: Double = 0.3, fallHysteresisC: Double = CurveSettings.defaultFallHysteresisC) {
        self.source = source
        self.points = points
        self.emaAlpha = emaAlpha
        self.fallHysteresisC = fallHysteresisC
    }

    private enum CodingKeys: String, CodingKey { case source, points, emaAlpha, fallHysteresisC }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(source: c.value(.source, default: Self.defaultSource),
                  points: c.value(.points, default: CurveSettings.defaultPoints),
                  emaAlpha: c.value(.emaAlpha, default: 0.3),
                  fallHysteresisC: c.value(.fallHysteresisC, default: Self.defaultFallHysteresisC))
    }

    /// Points sorted by temperature (stable for equal temperatures).
    public var sortedPoints: [CurvePoint] {
        points.enumerated().sorted { ($0.element.tempC, $0.offset) < ($1.element.tempC, $1.offset) }.map(\.element)
    }

    public func normalized() -> CurveSettings {
        var copy = self
        copy.points = copy.points
            .filter { $0.tempC.isFinite && $0.percent.isFinite }
            .map { CurvePoint(tempC: min(max($0.tempC, 0), 130), percent: min(max($0.percent, 0), 100)) }
        if copy.points.isEmpty { copy.points = Self.defaultPoints }
        copy.points = CurveSettings(points: copy.points).sortedPoints
        copy.emaAlpha = sanitized(copy.emaAlpha, in: 0.05...1, fallback: 0.3)
        copy.fallHysteresisC = sanitized(copy.fallHysteresisC, in: 0...20, fallback: Self.defaultFallHysteresisC)
        return copy
    }
}

/// Battery-aware cooling: asks for fan speed when the battery gets warm, whatever the CPU does.
/// Linear from 0% at `startC` to `maxPercent` at `fullC`, flat above, applied to the battery
/// temperature plus its rise over the next `lookaheadSeconds` (only a rising trend counts), so a
/// pack warming while it charges gets air before it is warm.
public struct BatterySettings: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    public var startC: Double
    public var fullC: Double
    /// 0...100, fraction of the fan's `[min, max]` range demanded at `fullC` and above.
    public var maxPercent: Double
    /// How far ahead the rising trend is projected; 0 uses the temperature alone.
    public var lookaheadSeconds: Double
    /// Time constant of the slow average the trend is measured against (the slope is the gap
    /// between a fast and this slow average, so it reflects the last few minutes, not sensor steps).
    public var trendTauS: Double

    public static let defaultStartC: Double = 30
    public static let defaultFullC: Double = 33
    public static let defaultMaxPercent: Double = 100
    public static let defaultLookaheadSeconds: Double = 120
    public static let defaultTrendTauS: Double = 180

    public init(enabled: Bool = true, startC: Double = BatterySettings.defaultStartC,
                fullC: Double = BatterySettings.defaultFullC, maxPercent: Double = BatterySettings.defaultMaxPercent,
                lookaheadSeconds: Double = BatterySettings.defaultLookaheadSeconds,
                trendTauS: Double = BatterySettings.defaultTrendTauS) {
        self.enabled = enabled
        self.startC = startC
        self.fullC = fullC
        self.maxPercent = maxPercent
        self.lookaheadSeconds = lookaheadSeconds
        self.trendTauS = trendTauS
    }

    private enum CodingKeys: String, CodingKey { case enabled, startC, fullC, maxPercent, lookaheadSeconds, trendTauS }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: c.value(.enabled, default: true),
                  startC: c.value(.startC, default: Self.defaultStartC),
                  fullC: c.value(.fullC, default: Self.defaultFullC),
                  maxPercent: c.value(.maxPercent, default: Self.defaultMaxPercent),
                  lookaheadSeconds: c.value(.lookaheadSeconds, default: Self.defaultLookaheadSeconds),
                  trendTauS: c.value(.trendTauS, default: Self.defaultTrendTauS))
    }

    public func normalized() -> BatterySettings {
        var copy = self
        copy.startC = sanitized(copy.startC, in: 25...50, fallback: Self.defaultStartC)
        copy.fullC = sanitized(copy.fullC, in: (copy.startC + 1)...60, fallback: max(Self.defaultFullC, copy.startC + 1))
        copy.maxPercent = sanitized(copy.maxPercent, in: 0...100, fallback: Self.defaultMaxPercent)
        copy.lookaheadSeconds = sanitized(copy.lookaheadSeconds, in: 0...600, fallback: Self.defaultLookaheadSeconds)
        copy.trendTauS = sanitized(copy.trendTauS, in: 30...900, fallback: Self.defaultTrendTauS)
        return copy
    }
}

/// Power feedforward: raises the fans when SoC power climbs faster than its own slow average (a
/// workload starting), before the temperatures have had time to follow.
public struct FeedforwardSettings: Codable, Equatable, Hashable, Sendable {
    public var enabled: Bool
    /// Fast minus slow average (watts) that is ignored.
    public var deadbandW: Double
    /// Percent of the fan range per watt above the deadband.
    public var percentPerWatt: Double
    public var maxPercent: Double
    public var fastTauS: Double
    public var slowTauS: Double

    /// Defaults ignore the power steps of a steady workload (LLM token generation swings SoC power
    /// by several watts) and cap the boost well below the ceiling: feedforward only needs to get the
    /// fans moving early, the temperature-driven demand does the rest.
    public static let defaultDeadbandW: Double = 8
    public static let defaultMaxPercent: Double = 30

    public init(enabled: Bool = true, deadbandW: Double = FeedforwardSettings.defaultDeadbandW,
                percentPerWatt: Double = 3, maxPercent: Double = FeedforwardSettings.defaultMaxPercent,
                fastTauS: Double = 2, slowTauS: Double = 30) {
        self.enabled = enabled
        self.deadbandW = deadbandW
        self.percentPerWatt = percentPerWatt
        self.maxPercent = maxPercent
        self.fastTauS = fastTauS
        self.slowTauS = slowTauS
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, deadbandW, percentPerWatt, maxPercent, fastTauS, slowTauS
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(enabled: c.value(.enabled, default: true),
                  deadbandW: c.value(.deadbandW, default: Self.defaultDeadbandW),
                  percentPerWatt: c.value(.percentPerWatt, default: 3),
                  maxPercent: c.value(.maxPercent, default: Self.defaultMaxPercent),
                  fastTauS: c.value(.fastTauS, default: 2),
                  slowTauS: c.value(.slowTauS, default: 30))
    }

    public func normalized() -> FeedforwardSettings {
        var copy = self
        copy.deadbandW = sanitized(copy.deadbandW, in: 0...30, fallback: Self.defaultDeadbandW)
        copy.percentPerWatt = sanitized(copy.percentPerWatt, in: 0...20, fallback: 3)
        copy.maxPercent = sanitized(copy.maxPercent, in: 0...100, fallback: Self.defaultMaxPercent)
        copy.fastTauS = sanitized(copy.fastTauS, in: 0.5...30, fallback: 2)
        copy.slowTauS = sanitized(copy.slowTauS, in: 5...300, fallback: 30)
        copy.slowTauS = max(copy.slowTauS, 2 * copy.fastTauS)
        return copy
    }
}

/// Gains of Target mode's PI controller.
public struct TargetSettings: Codable, Equatable, Hashable, Sendable {
    /// Percent of the fan range per degree above the target.
    public var proportionalGain: Double
    /// Percent per degree-second above the target.
    public var integralGain: Double
    /// Moving-average factor on the input temperature (0 < alpha <= 1).
    public var emaAlpha: Double

    public init(proportionalGain: Double = 8, integralGain: Double = 0.3, emaAlpha: Double = 0.3) {
        self.proportionalGain = proportionalGain
        self.integralGain = integralGain
        self.emaAlpha = emaAlpha
    }

    private enum CodingKeys: String, CodingKey { case proportionalGain, integralGain, emaAlpha }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(proportionalGain: c.value(.proportionalGain, default: 8),
                  integralGain: c.value(.integralGain, default: 0.3),
                  emaAlpha: c.value(.emaAlpha, default: 0.3))
    }

    public func normalized() -> TargetSettings {
        var copy = self
        copy.proportionalGain = sanitized(copy.proportionalGain, in: 0.5...50, fallback: 8)
        copy.integralGain = sanitized(copy.integralGain, in: 0...5, fallback: 0.3)
        copy.emaAlpha = sanitized(copy.emaAlpha, in: 0.05...1, fallback: 0.3)
        return copy
    }
}

/// The complete control intent: per-fan modes plus the shared rule and curve configuration.
public struct Policy: Codable, Equatable, Hashable, Sendable {
    /// One entry per fan, by fan index. May be shorter than the fan count (missing entries behave
    /// as default `FanPolicy()`, i.e. auto); use `fanPolicy(at:)`.
    public var perFan: [FanPolicy]
    /// When true, moving one slider moves the others by normalized position (SPEC 5.2).
    public var linkFans: Bool
    public var boost: BoostSettings
    public var curve: CurveSettings
    /// Target mode: the hottest CPU/GPU/SoC die temperature to hold, in Celsius. Measured on the
    /// filtered sensors (raw hotspots count `HotSetRules.rawHotspotOffsetC` lower), which genuinely
    /// run in the 90s under sustained load; the range therefore reaches up to 100 C.
    public var targetTempC: Double
    public var target: TargetSettings
    public var battery: BatterySettings
    public var feedforward: FeedforwardSettings
    /// Ceiling for the combined demand of Boost, Curve, Target and Smart Cooling (percent of the
    /// fan range). Sustained 100 % wears fans for little gain. Emergencies, Manual and Max ignore it.
    public var maxAutoPercent: Double
    /// Smart Cooling's thermal term: SoC power baseline plus a chip-temperature trim and the danger
    /// rule (see `PowerFloorSettings`; the key keeps its old name).
    public var powerFloor: PowerFloorSettings
    /// Keep demand-driven fans running (not released) while on the power adapter.
    public var hold: HoldSettings

    public static let defaultTargetTempC: Double = 92
    public static let targetTempRange: ClosedRange<Double> = 70...100
    public static let maxAutoPercentRange: ClosedRange<Double> = 40...100

    public init(perFan: [FanPolicy] = [], linkFans: Bool = true,
                boost: BoostSettings = BoostSettings(), curve: CurveSettings = CurveSettings(),
                targetTempC: Double = Policy.defaultTargetTempC,
                target: TargetSettings = TargetSettings(), battery: BatterySettings = BatterySettings(),
                feedforward: FeedforwardSettings = FeedforwardSettings(), maxAutoPercent: Double = 100,
                powerFloor: PowerFloorSettings = PowerFloorSettings(), hold: HoldSettings = HoldSettings()) {
        self.perFan = perFan
        self.linkFans = linkFans
        self.boost = boost
        self.curve = curve
        self.targetTempC = targetTempC
        self.target = target
        self.battery = battery
        self.feedforward = feedforward
        self.maxAutoPercent = maxAutoPercent
        self.powerFloor = powerFloor
        self.hold = hold
    }

    private enum CodingKeys: String, CodingKey {
        case perFan, linkFans, boost, curve, targetTempC, target, battery, feedforward, maxAutoPercent
        case powerFloor, hold
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var fans: [FanPolicy] = []
        if var list = try? c.nestedUnkeyedContainer(forKey: .perFan) {
            while !list.isAtEnd {
                if let fan = try? list.decode(FanPolicy.self) {
                    fans.append(fan)
                } else {
                    // Keep positions aligned with fan indices: a bad entry becomes the default.
                    _ = try? list.decode(DiscardedValue.self)
                    fans.append(FanPolicy())
                }
            }
        }
        self.init(perFan: fans,
                  linkFans: c.value(.linkFans, default: true),
                  boost: c.value(.boost, default: BoostSettings()),
                  curve: c.value(.curve, default: CurveSettings()),
                  targetTempC: c.value(.targetTempC, default: Policy.defaultTargetTempC),
                  target: c.value(.target, default: TargetSettings()),
                  battery: c.value(.battery, default: BatterySettings()),
                  feedforward: c.value(.feedforward, default: FeedforwardSettings()),
                  maxAutoPercent: c.value(.maxAutoPercent, default: 100),
                  powerFloor: c.value(.powerFloor, default: PowerFloorSettings()),
                  hold: c.value(.hold, default: HoldSettings()))
    }

    /// Policy of fan `index`; the default (auto) if none is stored.
    public func fanPolicy(at index: Int) -> FanPolicy {
        perFan.indices.contains(index) ? perFan[index] : FanPolicy()
    }

    /// Stores `policy` for fan `index`, padding with defaults as needed.
    public mutating func setFanPolicy(_ policy: FanPolicy, at index: Int) {
        guard index >= 0, index <= Constants.maxFanIndex else { return }
        while perFan.count <= index { perFan.append(FanPolicy()) }
        perFan[index] = policy
    }

    /// Sets the mode of every fan (the global segmented control).
    public mutating func setMode(_ mode: ControlMode, fanCount: Int) {
        let count = max(0, min(fanCount, Constants.maxFanIndex + 1))
        while perFan.count < count { perFan.append(FanPolicy()) }
        for i in perFan.indices { perFan[i].mode = mode }
    }

    /// The mode shared by all of the first `fanCount` fans, or nil when they differ.
    public func uniformMode(fanCount: Int) -> ControlMode? {
        guard fanCount > 0 else { return nil }
        let modes = (0..<fanCount).map { fanPolicy(at: $0).mode }
        return modes.allSatisfy { $0 == modes[0] } ? modes[0] : nil
    }

    /// Resizes `perFan` to exactly `fanCount` entries.
    public func normalized(fanCount: Int? = nil) -> Policy {
        var copy = self
        copy.perFan = copy.perFan.prefix(Constants.maxFanIndex + 1).map { $0.normalized() }
        if let fanCount {
            let count = max(0, min(fanCount, Constants.maxFanIndex + 1))
            if copy.perFan.count > count { copy.perFan.removeLast(copy.perFan.count - count) }
            while copy.perFan.count < count { copy.perFan.append(FanPolicy()) }
        }
        copy.boost = copy.boost.normalized()
        copy.curve = copy.curve.normalized()
        copy.target = copy.target.normalized()
        copy.battery = copy.battery.normalized()
        copy.feedforward = copy.feedforward.normalized()
        copy.targetTempC = sanitized(copy.targetTempC, in: Self.targetTempRange, fallback: Self.defaultTargetTempC)
        copy.maxAutoPercent = sanitized(copy.maxAutoPercent, in: Self.maxAutoPercentRange, fallback: 100)
        copy.powerFloor = copy.powerFloor.normalized()
        copy.hold = copy.hold.normalized()
        return copy
    }
}
