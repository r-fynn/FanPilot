import FanPilotControl
import FanPilotKit
import FanPilotSensors
import SwiftUI

/// Battery-aware cooling, power feedforward and Target gains (Fans pane).
struct SmartCoolingView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let policy = model.settings.policy
        VStack(alignment: .leading, spacing: 14) {
            Text("These add to Boost, Curve and Target modes: the fans follow the highest of the mode\u{2019}s own demand and these. Auto, Manual and Max are unaffected.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            batterySection(policy.battery)
            Divider()
            feedforwardSection(policy.feedforward)
            Divider()
            targetSection(policy.target)
            Divider()
            ceilingSection(policy.maxAutoPercent)
        }
        .font(.system(size: 12))
    }

    // MARK: Battery

    private func batterySection(_ battery: BatterySettings) -> some View {
        let unit = model.temperatureUnit
        return VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { battery.enabled }, set: { v in model.updateBattery { $0.enabled = v } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Keep the battery cool")
                    Text("Raises the fan speed as the battery warms, between the start and full temperatures.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            row("Start at") {
                Stepper(value: Binding(get: { battery.startC }, set: { v in model.updateBattery { $0.startC = v } }),
                        in: 25...50, step: 1) {
                    Text(Fmt.temperature(battery.startC, unit: unit)).monospacedDigit()
                }
            }
            .help("Below this battery temperature the battery asks for nothing.")
            row("Full request at") {
                Stepper(value: Binding(get: { battery.fullC }, set: { v in model.updateBattery { $0.fullC = v } }),
                        in: (battery.startC + 1)...60, step: 1) {
                    Text(Fmt.temperature(battery.fullC, unit: unit)).monospacedDigit()
                }
            }
            .help("At and above this battery temperature the battery asks for its maximum.")
            percentRow("Maximum", value: battery.maxPercent) { v in model.updateBattery { $0.maxPercent = v } }
            HStack {
                Text(batteryLive).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Reset to Defaults") { model.updateBattery { $0 = BatterySettings() } }
            }
        }
    }

    private var batteryLive: String {
        guard let c = model.temps.battery else { return "Battery now: no battery sensor" }
        let asking = model.lastOutput?.batteryPercent.map { " \u{2192} fans +\(Int($0.rounded())) %" } ?? ""
        return "Battery now: \(Fmt.temperature(c, unit: model.temperatureUnit))\(asking)"
    }

    // MARK: Power

    private func feedforwardSection(_ ff: FeedforwardSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { ff.enabled }, set: { v in model.updateFeedforward { $0.enabled = v } })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("React to power draw")
                    Text("Speeds the fans up as soon as the chip\u{2019}s power rises, before the temperature follows, then fades.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            row("Ignore rises below") {
                Stepper(value: Binding(get: { ff.deadbandW }, set: { v in model.updateFeedforward { $0.deadbandW = v } }),
                        in: 0...30, step: 1) {
                    Text(String(format: "%.0f W", ff.deadbandW)).monospacedDigit()
                }
            }
            .help("A rise in power smaller than this asks for nothing.")
            row("Fan speed per watt") {
                Stepper(value: Binding(get: { ff.percentPerWatt }, set: { v in model.updateFeedforward { $0.percentPerWatt = v } }),
                        in: 0...20, step: 0.5) {
                    Text(String(format: "%.1f %% per W", ff.percentPerWatt)).monospacedDigit()
                }
            }
            .help("Fan range requested for each watt of power rise above the dead band.")
            percentRow("Maximum", value: ff.maxPercent) { v in model.updateFeedforward { $0.maxPercent = v } }
            row("Fast average") {
                Stepper(value: Binding(get: { ff.fastTauS }, set: { v in model.updateFeedforward { $0.fastTauS = v } }),
                        in: 0.5...30, step: 0.5) {
                    Text(String(format: "%.1f s", ff.fastTauS)).monospacedDigit()
                }
            }
            .help("Time constant of the quick power average: how fast a rise is noticed.")
            row("Slow average") {
                Stepper(value: Binding(get: { ff.slowTauS }, set: { v in model.updateFeedforward { $0.slowTauS = v } }),
                        in: 5...300, step: 5) {
                    Text(String(format: "%.0f s", ff.slowTauS)).monospacedDigit()
                }
            }
            .help("Time constant of the slow power average: how long a rise keeps asking before it fades.")
            HStack {
                Text(powerLive).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("Reset to Defaults") { model.updateFeedforward { $0 = FeedforwardSettings() } }
            }
        }
    }

    private var powerLive: String {
        if model.socReader == nil { return "SoC power is not available on this Mac." }
        guard let p = model.socPower else { return "SoC now: measuring\u{2026}" }
        let asking = model.lastOutput?.feedforwardPercent.map { " \u{2192} fans +\(Int($0.rounded())) %" } ?? ""
        return String(format: "SoC now: %.1f W (CPU %.1f, GPU %.1f, DRAM %.1f)", p.socW, p.cpuW, p.gpuW, p.dramW) + asking
    }

    // MARK: Target

    private func targetSection(_ target: TargetSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Target Mode Response").font(.system(size: 12, weight: .semibold))
            row("Proportional") {
                Stepper(value: Binding(get: { target.proportionalGain }, set: { v in model.updateTarget { $0.proportionalGain = v } }),
                        in: 0.5...50, step: 0.5) {
                    Text(String(format: "%.1f %% per \u{00B0}C", target.proportionalGain)).monospacedDigit()
                }
            }
            .help("Fan range added for every degree above the target.")
            row("Integral") {
                Stepper(value: Binding(get: { target.integralGain }, set: { v in model.updateTarget { $0.integralGain = v } }),
                        in: 0...5, step: 0.05) {
                    Text(String(format: "%.2f %% per \u{00B0}C\u{00B7}s", target.integralGain)).monospacedDigit()
                }
            }
            .help("Fan range added per second for every degree above the target; removes a steady offset.")
            row("Smoothing") {
                Slider(value: Binding(get: { target.emaAlpha }, set: { v in model.updateTarget { $0.emaAlpha = v } }), in: 0.05...1)
                    .frame(maxWidth: 160)
                Text(String(format: "%.2f", target.emaAlpha)).monospacedDigit()
            }
            .help("How quickly the controller follows the temperature. Lower is smoother and slower; 1 is no smoothing.")
            HStack {
                Spacer()
                Button("Reset to Defaults") { model.updateTarget { $0 = TargetSettings() } }
            }
        }
    }

    // MARK: Ceiling

    private func ceilingSection(_ maxAuto: Double) -> some View {
        row("Highest automatic fan speed") {
            Stepper(value: Binding(get: { maxAuto }, set: { v in model.setMaxAutoPercent(v) }),
                    in: Policy.maxAutoPercentRange, step: 5) {
                Text("\(Int(maxAuto)) %").monospacedDigit()
            }
        }
        .help("Caps Boost, Curve, Target and Smart Cooling. Emergencies still use full speed.")
    }

    // MARK: Rows

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 190, alignment: .leading)
            content()
        }
    }

    private func percentRow(_ title: String, value: Double, set: @escaping (Double) -> Void) -> some View {
        row(title) {
            Stepper(value: Binding(get: { value }, set: set), in: 0...100, step: 5) {
                Text("\(Int(value)) %").monospacedDigit()
            }
        }
        .help("The most this input can ask of the fans, as a share of their range.")
    }
}

/// "Battery 35.1 \u{00B0}C \u{2192} fans +3 % \u{00B7} Power rising \u{2192} fans +12 %": what the smart-cooling
/// inputs ask of the fans right now, on top of the mode.
struct SmartCoolingLine: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let text {
            Text(text)
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .help("What the battery temperature and the power draw ask of the fans, on top of the mode")
        }
    }

    private var text: String? {
        switch model.controlMode {
        case .boost, .curve, .target: break
        default: return nil
        }
        var battery: String?
        if let percent = model.lastOutput?.batteryPercent {
            let temperature = model.temps.battery.map { "Battery \(Fmt.temperature($0, unit: model.temperatureUnit))" } ?? "Battery"
            battery = "\(temperature) \u{2192} fans +\(Int(percent.rounded())) %"
        }
        let power = model.lastOutput?.feedforwardPercent.map { "Power rising \u{2192} fans +\(Int($0.rounded())) %" }
        let parts = [battery, power].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }
}
