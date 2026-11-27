import Foundation

/// One control tick of the history strip. Missing inputs stay nil (a gap, never a made-up value).
struct HistorySample: Equatable {
    var time: Date
    var gpuC: Double?
    var fanPercent: Double?
    var socW: Double?
    var batteryC: Double?
}

/// What the app has seen since local midnight: the battery maximum, the time spent warm and how
/// often the safety limit tripped. Kept in memory; a relaunch starts the day afresh.
struct DayStats: Equatable {
    var dayStart: Date
    var batteryMaxC: Double?
    var batterySecondsAbove: TimeInterval = 0
    var safetyTrips = 0
}

/// In-memory ring buffer behind the main window's history strip: one sample per control tick, at
/// most `capacity` (one hour at one tick per second). Separate from `AppModel` so a tick does not
/// re-render views that do not show history.
@MainActor
final class HistoryStore: ObservableObject {
    static let capacity = 3600
    /// A gap longer than this (sleep, a stalled app) is not counted as time above the threshold.
    static let maxCountedGap: TimeInterval = 5

    private(set) var samples: [HistorySample] = []
    private(set) var day: DayStats
    private var calendar: Calendar

    init(now: Date = Date(), calendar: Calendar = .current) {
        self.calendar = calendar
        day = DayStats(dayStart: calendar.startOfDay(for: now))
    }

    /// Adds a sample. `warmAboveC` is the battery temperature that counts as warm for the day's total.
    func record(_ sample: HistorySample, warmAboveC: Double) {
        rollDayIfNeeded(sample.time)
        if let previous = samples.last {
            let dt = sample.time.timeIntervalSince(previous.time)
            if dt <= 0 { return }
            if let c = sample.batteryC, c > warmAboveC { day.batterySecondsAbove += min(dt, Self.maxCountedGap) }
        }
        if let c = sample.batteryC { day.batteryMaxC = max(day.batteryMaxC ?? c, c) }
        samples.append(sample)
        if samples.count > Self.capacity { samples.removeFirst(samples.count - Self.capacity) }
        objectWillChange.send()
    }

    func recordSafetyTrip(at time: Date = Date()) {
        rollDayIfNeeded(time)
        day.safetyTrips += 1
        objectWillChange.send()
    }

    /// Trips counted today (zero once midnight has passed without a new one).
    func safetyTrips(now: Date = Date()) -> Int {
        calendar.startOfDay(for: now) == day.dayStart ? day.safetyTrips : 0
    }

    private func rollDayIfNeeded(_ time: Date) {
        let start = calendar.startOfDay(for: time)
        if start > day.dayStart { day = DayStats(dayStart: start) }
    }

    /// The last `window` seconds, averaged into at most `points` buckets for drawing. A bucket with
    /// no value for a series yields nil, which the chart draws as a gap.
    func thinned(window: TimeInterval = 3600, points: Int = 360, now: Date = Date()) -> [HistorySample] {
        let from = now.addingTimeInterval(-window)
        let recent = samples.filter { $0.time >= from }
        guard recent.count > points, points > 0 else { return recent }
        let size = Double(recent.count) / Double(points)
        return (0..<points).compactMap { bucket in
            let lo = Int((Double(bucket) * size).rounded(.down))
            let hi = min(recent.count, Int((Double(bucket + 1) * size).rounded(.down)))
            guard lo < hi else { return nil }
            let slice = recent[lo..<hi]
            func mean(_ path: KeyPath<HistorySample, Double?>) -> Double? {
                let values = slice.compactMap { $0[keyPath: path] }
                return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
            }
            return HistorySample(time: slice[slice.endIndex - 1].time, gpuC: mean(\.gpuC), fanPercent: mean(\.fanPercent),
                                 socW: mean(\.socW), batteryC: mean(\.batteryC))
        }
    }
}
