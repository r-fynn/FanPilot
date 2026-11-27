import FanPilotKit
import SwiftUI

/// The last hour as four small, aligned lines (GPU temperature, fan speed, SoC power, battery
/// temperature), each labelled directly with its current value instead of a legend. One muted
/// system color per series, so it reads the same in light and dark. Below, today's battery insight.
struct HistoryStrip: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var store: HistoryStore

    private let window: TimeInterval = 3600

    private struct Series: Identifiable {
        var id: String
        var name: String
        var color: Color
        var values: [Double?]
        /// Fixed value range, or nil to fit the data (with a minimum span).
        var fixed: ClosedRange<Double>?
        var minSpan: Double
        var label: String
    }

    var body: some View {
        let now = Date()
        let points = store.thinned(window: window, now: now)
        let rows = series(points)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SectionHeader(symbol: "chart.xyaxis.line", title: "Last 60 Minutes")
                Spacer()
            }
            .frame(height: 30)
            if rows.isEmpty {
                Text("Collecting data\u{2026}").font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 3) {
                    ForEach(rows) { row in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(row.name).font(.system(size: 10)).foregroundStyle(.secondary)
                                Text(row.label).font(.system(size: 12, weight: .medium)).monospacedDigit()
                            }
                            .frame(width: 110, alignment: .leading)
                            Sparkline(times: points.map(\.time), values: row.values, color: row.color,
                                      fixed: row.fixed, minSpan: row.minSpan, now: now, window: window)
                                .frame(height: 22)
                        }
                    }
                }
                if let insight = batteryInsight {
                    Text(insight).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: Data

    private func series(_ points: [HistorySample]) -> [Series] {
        let unit = model.temperatureUnit
        let last = store.samples.last
        var list: [Series] = []
        func add(_ id: String, _ name: String, _ color: Color, _ path: KeyPath<HistorySample, Double?>,
                 fixed: ClosedRange<Double>? = nil, span: Double, label: (Double) -> String) {
            let values = points.map { $0[keyPath: path] }
            guard values.contains(where: { $0 != nil }) else { return }
            let current = last?[keyPath: path].map(label) ?? "N/A"
            list.append(Series(id: id, name: name, color: color, values: values, fixed: fixed, minSpan: span, label: current))
        }
        add("gpu", "GPU, hottest", Color(nsColor: .systemOrange), \.gpuC, span: 10) { Fmt.temperature($0, unit: unit) }
        add("fan", "Fans", Color(nsColor: .systemBlue), \.fanPercent, fixed: 0...100, span: 100) { "\(Int($0.rounded())) %" }
        add("soc", "SoC power", Color(nsColor: .systemPurple), \.socW, span: 10) { String(format: "%.1f W", $0) }
        add("battery", "Battery", Color(nsColor: .systemGreen), \.batteryC, span: 5) { Fmt.temperature($0, unit: unit) }
        return list
    }

    /// "Battery today: max 36.2 \u{00B0}C, 12 min above 35 \u{00B0}C"
    private var batteryInsight: String? {
        let day = store.day
        guard let max = day.batteryMaxC else { return nil }
        let unit = model.temperatureUnit
        let minutes = Int((day.batterySecondsAbove / 60).rounded())
        return "Battery today: max \(unit.format(celsius: max)), \(minutes) min above \(unit.format(celsius: AppModel.batteryWarmC))"
    }
}

/// A line over a fixed time window ending now, with a faint fill, a gap where a value is missing
/// and a dot on the latest value.
private struct Sparkline: View {
    var times: [Date]
    var values: [Double?]
    var color: Color
    var fixed: ClosedRange<Double>?
    var minSpan: Double
    var now: Date
    var window: TimeInterval

    var body: some View {
        Canvas { context, size in
            let present = values.compactMap { $0 }
            guard !present.isEmpty else { return }
            var lo = fixed?.lowerBound ?? present.min()!
            var hi = fixed?.upperBound ?? present.max()!
            if hi - lo < minSpan {
                let mid = (hi + lo) / 2
                lo = mid - minSpan / 2
                hi = mid + minSpan / 2
            }
            let pad: CGFloat = 3
            func point(_ index: Int, _ value: Double) -> CGPoint {
                let x = size.width * CGFloat(1 - now.timeIntervalSince(times[index]) / window)
                let y = pad + (size.height - 2 * pad) * CGFloat(1 - (value - lo) / (hi - lo))
                return CGPoint(x: min(max(x, 0), size.width), y: y)
            }
            // Faint baseline so an empty stretch still reads as a time axis.
            var base = Path()
            base.move(to: CGPoint(x: 0, y: size.height - 0.5))
            base.addLine(to: CGPoint(x: size.width, y: size.height - 0.5))
            context.stroke(base, with: .color(.secondary.opacity(0.25)), lineWidth: 0.5)

            var line = Path()
            var fill = Path()
            var runStart: CGPoint?
            var previous: CGPoint?
            func closeRun() {
                if let start = runStart, let end = previous {
                    fill.addLine(to: CGPoint(x: end.x, y: size.height))
                    fill.addLine(to: CGPoint(x: start.x, y: size.height))
                    fill.closeSubpath()
                }
                runStart = nil
                previous = nil
            }
            for (index, value) in values.enumerated() {
                guard let value else { closeRun(); continue }
                let p = point(index, value)
                if runStart == nil {
                    runStart = p
                    line.move(to: p)
                    fill.move(to: p)
                } else {
                    line.addLine(to: p)
                    fill.addLine(to: p)
                }
                previous = p
            }
            let lastPoint = previous
            closeRun()
            context.fill(fill, with: .color(color.opacity(0.12)))
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            if let lastPoint {
                context.fill(Path(ellipseIn: CGRect(x: lastPoint.x - 2.5, y: lastPoint.y - 2.5, width: 5, height: 5)), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}
