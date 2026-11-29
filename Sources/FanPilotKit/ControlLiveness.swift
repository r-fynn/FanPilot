import Foundation

/// How old a SoC power sample may be before the controller must stop using it.
public enum PowerFreshness {
    /// max(10 s, 3 x the sensor update interval).
    public static func maxAge(updateInterval: TimeInterval) -> TimeInterval {
        max(10, 3 * (updateInterval.isFinite ? updateInterval : 0))
    }

    /// `value` if it was read successfully within `maxAge`, else nil (the power engines then reset).
    public static func usable<T>(_ value: T?, readAt: TimeInterval?, now: TimeInterval,
                                 updateInterval: TimeInterval) -> T? {
        guard let value, let readAt, now - readAt <= maxAge(updateInterval: updateInterval) else { return nil }
        return value
    }
}

/// When the app last completed a control tick, shared between the main-thread control loop and the
/// helper client's I/O queue. The heartbeat renews leases only while this is fresh: a wedged
/// control loop must let its leases lapse so the helper's guard takes over, instead of keeping
/// stale targets alive from a background queue. Thread-safe.
public final class ControlProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTickAt: TimeInterval?
    public let staleAfter: TimeInterval

    /// max(15 s, 3 x the control tick interval + 5 s).
    public static func staleLimit(tickInterval: TimeInterval) -> TimeInterval {
        max(15, 3 * tickInterval + 5)
    }

    public init(tickInterval: TimeInterval = 1) {
        staleAfter = Self.staleLimit(tickInterval: tickInterval)
    }

    public func record(now: TimeInterval) {
        lock.lock(); lastTickAt = now; lock.unlock()
    }

    public func forget() {
        lock.lock(); lastTickAt = nil; lock.unlock()
    }

    /// True if leases may be renewed: a control tick completed within `staleAfter`, or none has run
    /// yet (no command was sent, so there is nothing to keep alive).
    public func allowsLeaseRenewal(now: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let lastTickAt else { return true }
        return now - lastTickAt <= staleAfter
    }
}
