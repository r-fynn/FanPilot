import FanPilotControl
import FanPilotKit
import FanPilotSensors
import SwiftUI

/// Smart Cooling settings (Fans pane): the few choices that matter up front, the tuning behind
/// a collapsed "Advanced".
struct SmartCoolingView: View {
    @EnvironmentObject var model: AppModel
    @State private var advancedOpen = false

    var body: some View {
        let policy = model.settings.policy
        VStack(alignment: .leading, spacing: 12) {
            Text("Smart mode adds these to your curve. Boost and Target modes use them too.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            noiseLimit(policy.maxAutoPercent)
            batteryToggle(policy.battery)
            powerToggle(policy.feedforward)
            powerFloorGroup(policy.powerFloor)
            holdGroup(policy.hold)
            SecondsSlider(title: "Speed up over", value: policy.boost.rampUpSeconds, range: 1...120,
                          help: "How long the fans take to speed up. Applies to every mode.") { v in model.updateBoost { $0.rampUpSeconds = v } }
            SecondsSlider(title: "Slow down over", value: policy.boost.rampDownSeconds, range: 1...120,
                          help: "How long the fans take to slow down. Applies to every mode.") { v in model.updateBoost { $0.rampDownSeconds = v } }
            SecondsSlider(title: "Wait before taking over", value: policy.boost.engageDelaySeconds, range: BoostSettings.engageDelayRange,
                          help: "Short bursts of load stay with macOS.") { v in model.updateBoost { $0.engageDelaySeconds = v } }

            DisclosureGroup("Advanced", isExpanded: $advancedOpen) {
                VStack(alignment: .leading, spacing: 14) {
                    batteryAdvanced(policy.battery)
                    Divider()
                    feedforwardAdvanced(policy.feedforward)
                    Divider()
                    targetSection(policy.target)
                    Divider()
                    SecondsSlider(title: "Hand back after", value: policy.boost.releaseDelaySeconds, range: 0...120,
                                  help: "Once nothing asks for the fans and they are back at minimum.") { v in model.updateBoost { $0.releaseDelaySeconds = v } }
                }
                .padding(.top, 8)
            }
        }
        .font(.system(size: 12))
    }

    // MARK: Visible

    private func noiseLimit(_ maxAuto: Double) -> some View {
        row("Noise limit: never above") {
            Stepper(value: Binding(get: { maxAuto }, set: { v in model.setMaxAutoPercent(v) }),
                    in: Policy.maxAutoPercentRange, step: 5) {
                Text("\(Int(maxAuto)) %").monospacedDigit()
            }
        }
        .help("Caps what Smart Cooling, Boost and Target ask for. The safety limit still uses full speed.")
    }

    private func batteryToggle(_ battery: BatterySettings) -> some View {
        let unit = model.temperatureUnit
        return HStack(spacing: 10) {
            Toggle("Keep the battery cool", isOn: Binding(get: { battery.enabled }, set: { v in model.updateBattery { $0.enabled = v } }))
                .help("Speeds the fans up as the battery warms.")
            Spacer(minLength: 8)
            Text("from").foregroundStyle(.secondary)
            Stepper(value: Binding(get: { battery.startC }, set: { v in
                // Keep "strongest at" above the start so the stored value is the one in effect.
                model.updateBattery { $0.startC = v; $0.fullC = max($0.fullC, v + 1) }
            }), in: 25...50, step: 1) {
                Text(Fmt.temperature(battery.startC, unit: unit)).monospacedDigit()
            }
            .disabled(!battery.enabled)
        }
    }

    private func powerToggle(_ ff: FeedforwardSettings) -> some View {
        Toggle("React to power draw", isOn: Binding(get: { ff.enabled }, set: { v in model.updateFeedforward { $0.enabled = v } }))
            .help("Speeds the fans up when the chip\u{2019}s power jumps, before it heats up.")
    }

    private func powerFloorGroup(_ pf: PowerFloorSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Cool by power", isOn: Binding(get: { pf.enabled }, set: { v in model.updatePowerFloor { $0.enabled = v } }))
                .help("Sets a fan speed from the chip\u{2019}s power, which the temperature sensors only show later. Never lowers what the curve or Target asks for.")
            if pf.enabled {
                row("Start at") {
                    Stepper(value: Binding(get: { pf.startW }, set: { v in model.updatePowerFloor { $0.startW = v; $0.fullW = max($0.fullW, v + 1) } }),
                            in: 1...60, step: 1) {
                        Text("\(Int(pf.startW)) W").monospacedDigit()
                    }
                }
                .help("At this SoC power the fans get 0 % from this rule.")
                row("Full speed at") {
                    Stepper(value: Binding(get: { pf.fullW }, set: { v in model.updatePowerFloor { $0.fullW = v } }),
                            in: (pf.startW + 1)...80, step: 1) {
                        Text("\(Int(pf.fullW)) W").monospacedDigit()
                    }
                }
                .help("At and above this SoC power this rule asks for its maximum.")
                SecondsSlider(title: "Keep for", value: pf.holdSeconds, range: 0...1800,
                              help: "How long the speed stays after the load ends, while the chip is still hot.") { v in model.updatePowerFloor { $0.holdSeconds = v } }
            }
        }
    }

    private func holdGroup(_ hold: HoldSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Keep fans running on power adapter", isOn: Binding(get: { hold.onAdapter }, set: { v in model.updateHold { $0.onAdapter = v } }))
                .help("Instead of handing the fans back to macOS (which may stop them) when nothing asks for cooling, keep them at this speed.")
            if hold.onAdapter {
                percentRow("Floor", value: hold.floorPercent) { v in model.updateHold { $0.floorPercent = v } }
            }
        }
    }

    // MARK: Advanced

    private func batteryAdvanced(_ battery: BatterySettings) -> some View {
        let unit = model.temperatureUnit
        return VStack(alignment: .leading, spacing: 8) {
            Text("Battery").font(.system(size: 12, weight: .semibold))
            row("Strongest at") {
                Stepper(value: Binding(get: { battery.fullC }, set: { v in model.updateBattery { $0.fullC = v } }),
                        in: (battery.startC + 1)...60, step: 1) {
                    Text(Fmt.temperature(battery.fullC, unit: unit)).monospacedDigit()
                }
            }
            .help("At and above this battery temperature the battery asks for its most.")
            percentRow("Up to", value: battery.maxPercent) { v in model.updateBattery { $0.maxPercent = v } }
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

    private func feedforwardAdvanced(_ ff: FeedforwardSettings) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Power draw").font(.system(size: 12, weight: .semibold))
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
            percentRow("Up to", value: ff.maxPercent) { v in model.updateFeedforward { $0.maxPercent = v } }
            row("Fast average") {
                Stepper(value: Binding(get: { ff.fastTauS }, set: { v in
                    // The slow average is at least twice the fast one; keep the stored value in step.
                    model.updateFeedforward { $0.fastTauS = v; $0.slowTauS = max($0.slowTauS, 2 * v) }
                }), in: 0.5...30, step: 0.5) {
                    Text(String(format: "%.1f s", ff.fastTauS)).monospacedDigit()
                }
            }
            .help("How fast a rise is noticed.")
            row("Slow average") {
                Stepper(value: Binding(get: { ff.slowTauS }, set: { v in model.updateFeedforward { $0.slowTauS = v } }),
                        in: max(5, 2 * ff.fastTauS)...300, step: 5) {
                    Text(String(format: "%.0f s", ff.slowTauS)).monospacedDigit()
                }
            }
            .help("How long a rise keeps asking before it fades. At least twice the fast average.")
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

