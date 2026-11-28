import Foundation
import FanPilotKit

/// Fan demand from the level of SoC power: 0 % at `startW`, `maxPercent` at `fullW`, linear between.
/// The power is smoothed with a short time constant and a reached level is kept for `holdSeconds`,
/// so brief pauses inside a heavy workload do not let the fans fall back.
public struct PowerFloorEngine: Equatable, Sendable {
    /// A longer gap between samples (sleep, a stalled poll) counts as this many seconds.
    public static let maxStepSeconds: TimeInterval = 10

    public private(set) var averageW: Double?
    private var lastAt: TimeInterval?
    private var heldPercent: Double = 0
    private var heldAt: TimeInterval = 0

    public init() {}

    public mutating func reset() {
        averageW = nil
        lastAt = nil
        heldPercent = 0
        heldAt = 0
    }

    /// Percent to demand (0 < p <= 100) or nil for "nothing".
    /// `hotC` (the hottest reading) ends a hold early once the chip has cooled below
    /// `holdReleaseBelowC`; nil keeps the plain time-based hold.
    public mutating func evaluate(powerW: Double?, settings: PowerFloorSettings, now: TimeInterval,
                                  hotC: Double? = nil) -> Double? {
        let s = settings.normalized()
        guard s.enabled, let powerW, powerW.isFinite, powerW >= 0 else {
            reset()
            return nil
        }
        if let avg = averageW, let last = lastAt {
            let dt = now - last
            if dt > 0 {
                let step = Swift.min(dt, Self.maxStepSeconds)
                averageW = avg + (1 - exp(-step / s.tauS)) * (powerW - avg)
                lastAt = now
            }
        } else {
            averageW = powerW
            lastAt = now
        }
        let avg = averageW ?? powerW
        let raw = s.maxPercent * Swift.min(Swift.max((avg - s.startW) / (s.fullW - s.startW), 0), 1)
        let cooled = s.holdReleaseBelowC > 0 && (hotC.map { $0 < s.holdReleaseBelowC } ?? false)
        if raw >= heldPercent || now - heldAt >= s.holdSeconds || cooled {
            heldPercent = raw
            heldAt = now
        }
        return heldPercent > 0 ? heldPercent : nil
    }
}
