import FanPilotKit
import Foundation

/// Unadjusted, freshly acquired input. Provider aliases use the same canonical id.
public struct ShadowSample: Equatable, Sendable {
    public var key: String
    public var value: Double
    public var isFloat: Bool
    public var sampledAt: TimeInterval
    /// This independent provider currently evaluates raw without the legacy offset.
    public var conservativeRaw: Bool
    public init(key: String, value: Double, isFloat: Bool = true, sampledAt: TimeInterval, conservativeRaw: Bool = false) {
        self.key = key; self.value = value; self.isFloat = isFloat; self.sampledAt = sampledAt; self.conservativeRaw = conservativeRaw
    }
}

/// Diagnostic only. This state never authorizes a fan write or changes legacy polling.
public struct ShadowFailsafe: Sendable {
    public private(set) var active = false
    public private(set) var branch: String?
    public private(set) var since: TimeInterval?
    public private(set) var ordinary: ShadowSample?
    public private(set) var raw: ShadowSample?
    public private(set) var dwell: TimeInterval = 0
    public private(set) var referenceAge: TimeInterval?
    private var acquired: [String: TimeInterval] = [:]
    private var referenceAt: TimeInterval?
    private var filtered: Set<String> = []
    private var rawSince: TimeInterval?
    private var rawPreviousAt: TimeInterval?
    private var lastCoolAt: TimeInterval?
    private var previousAt: TimeInterval?
    private var coolSince: TimeInterval?
    private var blindSince: TimeInterval?
    private var confirmation: FailsafeMonitor
    public init(triggerC: Double) { confirmation = FailsafeMonitor(triggerC: triggerC, floorC: 40) }

    public private(set) var winner: ShadowSample?
    public func status(legacyActive: Bool) -> ShadowStatus {
        ShadowStatus(active: active, branch: branch, since: since, rawMax: raw?.value,
                     ordinaryMax: ordinary?.value, legacyActive: legacyActive)
    }

    /// One combined provider observation, not one call per provider. Repeated/backward timestamps
    /// cannot confirm, accumulate dwell, or clear. A missing branch breaks its continuity.
    @discardableResult
    public mutating func update(now: TimeInterval, samples: [ShadowSample], controlling: Bool) -> String? {
        if let previousAt, now <= previousAt { return nil }
        let contiguous = previousAt.map { now - $0 <= 1.5 } ?? false
        previousAt = now
        var unique: [String: ShadowSample] = [:]
        var conservative: ShadowSample?
        for sample in samples where now >= sample.sampledAt && now - sample.sampledAt <= 1.5 {
            guard sample.sampledAt > (acquired[sample.key] ?? -.infinity),
                  HotSetRules.usableTemperature(sample.value) != nil,
                  !(sample.isFloat && HotSetRules.isParked(sample.key, sample.value)) else { continue }
            if sample.isFloat && HotSetRules.isHotSMCKey(sample.key)
                && !HotSetRules.isOnRawGrid(sample.value) { referenceAt = max(referenceAt ?? -.infinity, sample.sampledAt) }
            if sample.isFloat && !HotSetRules.isOnRawGrid(sample.value)
                && !HotSetRules.mixedMaxKeys.contains(sample.key) { filtered.insert(sample.key) }
            if sample.conservativeRaw && sample.isFloat && HotSetRules.isRawCandidate(sample.key)
                && HotSetRules.isRawHotspot(sample.value), sample.value > (conservative?.value ?? -.infinity) {
                conservative = sample
            }
            // Both providers can read the same key during a tick. Keep the hotter read, once.
            if sample.value > (unique[sample.key]?.value ?? -.infinity) { unique[sample.key] = sample }
        }
        for (key, sample) in unique { acquired[key] = sample.sampledAt }
        ordinary = nil; raw = nil
        for sample in unique.values.sorted(by: { $0.key < $1.key }) {
            let isRaw = sample.isFloat && HotSetRules.isRawCandidate(sample.key)
                && !filtered.contains(sample.key) && HotSetRules.isRawHotspot(sample.value)
            if isRaw {
                if sample.value > (raw?.value ?? -.infinity) { raw = sample }
            } else if sample.value > (ordinary?.value ?? -.infinity) { ordinary = sample }
        }
        referenceAge = referenceAt.map { now - $0 }
        let hasReference = referenceAge.map { $0 <= HotSetRules.referenceHoldSeconds } ?? false
        let t = confirmation.triggerC
        let fallback = !hasReference ? raw : conservative
        let confirmationWinner: ShadowSample? = (fallback?.value ?? -.infinity) > (ordinary?.value ?? -.infinity) ? fallback : ordinary
        let ordinaryValue = confirmationWinner?.value ?? -.infinity
        let ordinaryHot = ordinaryValue.isFinite ? ordinaryValue : nil
        let confirmed = confirmation.update(now: now, hotMax: ordinaryHot, controlling: false)
        if let raw, raw.value >= t + 12 {
            let rawGap = rawPreviousAt.map { raw.sampledAt - $0 }
            if !contiguous || rawSince == nil || rawGap == nil || rawGap! <= 0 || rawGap! > 1.5 {
                rawSince = raw.sampledAt
            }
            rawPreviousAt = raw.sampledAt
            dwell = raw.sampledAt - (rawSince ?? raw.sampledAt)
        } else { rawSince = nil; rawPreviousAt = nil; dwell = 0 }
        if !contiguous { coolSince = nil }
        if active {
            // Keep entry attribution when its branch is missing; maxima still show current loss.
            winner = (branch == "ordinary" ? confirmationWinner : raw) ?? winner
        }
        if ordinary == nil && raw == nil {
            coolSince = nil
            if controlling || active {
                if blindSince == nil { blindSince = now }
                if active && now - (blindSince ?? now) >= FailsafeMonitor.blindSeconds {
                    active = false; since = nil
                    return "exit-blind"
                }
            }
            return nil
        }
        blindSince = nil
        if !active {
            var entry: String?
            if confirmed == .enteredHot(tempC: ordinaryHot ?? 0) || confirmation.isHot {
                entry = "ordinary" // includes conservative raw T/two-sample fallback
            }
            if let raw, raw.value >= t + 18 { entry = "raw-immediate" }
            else if dwell >= 3 { entry = "raw-dwell" }
            if let entry {
                active = true; branch = entry; since = now; coolSince = nil
                winner = entry == "ordinary" ? confirmationWinner : raw
                return "entry"
            }
        } else {
            // Require both observed branches: branch disappearance is never evidence of cooling.
            if let ordinary, let raw, ordinary.value < t - 7, raw.value < t + 5 {
                let acquiredAt = min(ordinary.sampledAt, raw.sampledAt)
                let gap = lastCoolAt.map { acquiredAt - $0 }
                if coolSince == nil || gap == nil || gap! <= 0 || gap! > 1.5 { coolSince = acquiredAt }
                lastCoolAt = acquiredAt
                if acquiredAt - (coolSince ?? acquiredAt) >= 10 {
                    active = false; since = nil; coolSince = nil
                    confirmation.reset()
                    return "exit"
                }
            } else { coolSince = nil; lastCoolAt = nil }
        }
        return nil
    }
}
