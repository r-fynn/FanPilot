import FanPilotControl
import FanPilotKit
import FanPilotSensors
import SwiftUI

// What the fans are doing and why, in one short line; plus the small model helpers the
// calmer UI shares (visible modes, safety-limit wording, stale-helper check, history).

extension AppModel {
    // MARK: Mode picker

    /// Modes the picker offers: System, Smart (the curve) and Manual, or every mode when the user
    /// asked for them. A hidden mode that is active stays visible so the selection is never blank.
    func visibleModes(including current: ControlMode? = nil) -> [ControlMode] {
        var modes: [ControlMode] = extras.showAllModes ? ControlMode.allCases : [.auto, .curve, .manual]
        if let current, !modes.contains(current) { modes.append(current) }
        return modes
    }

    // MARK: Safety limit

    /// Display name of the sensor that tripped the failsafe: the friendly name when the helper's key
    /// or id is in the current sensor list, else the key; "a sensor" when the helper did not say.
    func failsafeSensorName(_ raw: String?) -> String {
        guard var name = raw?.components(separatedBy: " (raw").first, !name.isEmpty else { return "a sensor" }
        name = name.trimmingCharacters(in: .whitespaces)
        if let reading = snapshot.readings.first(where: { $0.sensor.id == name || $0.sensor.key == name }) {
            return reading.sensor.name
        }
        if name.hasPrefix("smc:") { name.removeFirst(4) }
        if name.hasPrefix("hid:") { name.removeFirst(4) }
        return name
    }

    /// "Safety limit: GPU 1 97 °C (limit 95 °C). Full speed until below 88 °C."
    var safetyLimitBannerText: String {
        let unit = temperatureUnit
        let failsafe = helper.failsafe
        let who = failsafeSensorName(failsafe.sensor)
        let temp = failsafe.tempC.map { " \(unit.format(celsius: $0))" } ?? ""
        guard let limit = helper.hello?.failsafeTempC else { return "Safety limit: \(who)\(temp). Full speed until it cools." }
        return "Safety limit: \(who)\(temp) (limit \(unit.format(celsius: limit))). Full speed until below \(unit.format(celsius: limit - Self.failsafeClearMarginC))."
    }

    /// "Fans are at maximum and the chip is at 91 \u{00B0}C (goal 80 \u{00B0}C). Only less load will cool it."
    var saturationBannerText: String {
        let unit = temperatureUnit
        let now = temps.hotSetMax.map { unit.format(celsius: $0) } ?? "above its goal"
        return "Fans are at maximum and the chip is at \(now) (goal \(unit.format(celsius: settings.policy.targetTempC))). Only less load will cool it."
    }

    /// Same value as `FailsafeMonitor.clearMarginC` in the helper.
    static let failsafeClearMarginC = 7.0

    // MARK: Stale helper

    /// The installed helper was built from another revision than this app (or predates the stamp).
    var helperIsStale: Bool {
        guard helper.isConnected, let hello = helper.hello else { return false }
        return HelperFreshness.isStale(app: BuildStamp.commit, helperBuild: hello.build,
                                compatible: BuildStamp.helperCompatible)
    }

    // MARK: Parked cores

    /// A CPU core reading that is held or N/A while other CPU sensors still read: macOS parked it.
    func isParked(_ reading: SensorReading) -> Bool {
        guard reading.sensor.area == .cpu, reading.held || !reading.valid else { return false }
        return snapshot.readings.contains { $0.sensor.area == .cpu && $0.isLive }
    }

    // MARK: Fastest fan

    /// The fastest fan this tick: (commanded or, in system control, actual) percent of its range.
    var fastestFan: (info: FanInfo, percent: Double, commanded: Bool)? {
        var best: (info: FanInfo, percent: Double, commanded: Bool)?
        for info in fanInfos {
            let limits = FanLimits(info)
            guard limits.isUsable else { continue }
            var percent: Double?
            var commanded = false
            if case .rpm(let rpm)? = directive(forFan: info.index)?.command {
                percent = RPMMath.percent(forRPM: rpm, limits: limits)
                commanded = true
            } else if let actual = fanReading(info.index)?.actualRPM {
                percent = RPMMath.percent(forRPM: actual, limits: limits)
            }
            guard let percent else { continue }
            if best == nil || percent > best!.percent { best = (info, percent, commanded) }
        }
        return best
    }

    /// One line: "Fans 62 % \u{00B7} set by GPU 96 \u{00B0}C". Nil without fans.
    var fanStatusText: String? {
        guard hasFans, !fanInfos.isEmpty else { return nil }
        let unit = temperatureUnit
        let fast = fastestFan
        let percent = fast.map { Int($0.percent.rounded()) }
        let head = percent.map { "Fans \($0) %" } ?? "Fans"
        let system = "\(head) \u{00B7} macOS in control"

        if helper.failsafe.active {
            return helper.failsafe.isBlind ? "Fans \u{00B7} macOS in control" : "Fans 100 % \u{00B7} safety limit"
        }
        guard let mode = controlMode ?? fanInfos.first.map({ settings.policy.fanPolicy(at: $0.index).mode }) else { return system }
        switch mode {
        case .auto: return system
        case .manual: return percent.map { "Holding manual \($0) %" } ?? "Holding manual"
        case .max: return "Full speed (Max)"
        case .boost, .curve, .target:
            guard let fast, fast.commanded else { return system }
            let driver = lastOutput?.driver(forFan: fast.info.index)
            let why: String
            switch driver {
            case .curve(let source, let tempC):
                let name = source.displayName(in: snapshot)
                why = tempC.map { "set by curve (\(name) \(unit.format(celsius: $0)))" } ?? "set by curve"
            case .target(let tempC):
                why = tempC.map { "set by Target (\(unit.format(celsius: $0)))" } ?? "set by Target"
            case .boost(let id):
                if let rule = settings.policy.boost.rules.first(where: { $0.id == id }) {
                    let name = rule.sensor.displayName(in: snapshot)
                    why = temps.value(for: rule.sensor).map { "set by \(name) \(unit.format(celsius: $0))" } ?? "set by \(name)"
                } else {
                    why = "set by a boost rule"
                }
            case .battery(let tempC): why = "set by battery \(unit.format(celsius: tempC))"
            case .feedforward: why = "set by power surge"
            case .ceiling(let cap): why = "held at \(Int(cap.rounded())) % limit"
            case .emergency: why = "safety limit"
            case .thermal(let watts, let tempC):
                why = "set by power (\(Int(watts.rounded())) W)" + (tempC.map { ", chip \(unit.format(celsius: $0))" } ?? "")
            case .danger(let tempC): why = "chip hot and rising (\(unit.format(celsius: tempC)))"
            case .hold: why = "holding minimum (on adapter)"
            case .idleStopped: return "\(system) \u{00B7} waiting for macOS to start the fans"
            case .lost, .idle, nil: return system
            }
            return "\(head) \u{00B7} \(why)"
        }
    }

    // MARK: CSV

    /// Commanded speed of the fastest fan; nil while every fan is in system control.
    var commandedPercent: Double? {
        guard let fast = fastestFan, fast.commanded else { return nil }
        return fast.percent
    }

    /// Short driver name for the CSV: `curve`, `target`, `boost`, `battery`, `feedforward`, `ceiling`,
    /// `emergency`, `lost`, `idle`; empty when nothing is commanded.
    var csvDriver: String {
        guard let fast = fastestFan, fast.commanded else { return "" }
        switch lastOutput?.driver(forFan: fast.info.index) {
        case .curve: return "curve"
        case .target: return "target"
        case .boost: return "boost"
        case .battery: return "battery"
        case .feedforward: return "feedforward"
        case .ceiling: return "ceiling"
        case .emergency: return "emergency"
        case .lost: return "lost"
        case .idle: return "idle"
        case .thermal: return "power"
        case .danger: return "danger"
        case .hold: return "hold"
        case .idleStopped: return "idle-stop"
        case nil: return ""
        }
    }

    // MARK: History

    /// One history sample per control tick (called from `controlTick`; calls closer than 0.9 s are dropped).
    func recordHistory(now: Date = Date()) {
        if let last = history.samples.last, now.timeIntervalSince(last.time) < 0.9 { return }
        let gpu = snapshot.readings.filter { $0.valid && $0.sensor.area == .gpu && $0.value.isFinite }.map(\.value).max()
        let fan = fanInfos.compactMap { info -> Double? in
            let limits = FanLimits(info)
            guard limits.isUsable, let rpm = fanReading(info.index)?.actualRPM else { return nil }
            return RPMMath.percent(forRPM: rpm, limits: limits)
        }.max()
        history.record(HistorySample(time: now, gpuC: gpu, fanPercent: fan, socW: socPower?.socW, batteryC: temps.battery),
                       warmAboveC: Self.batteryWarmC)
    }

    /// Battery temperature that counts as "warm" in the day's insight line.
    static let batteryWarmC = 35.0
}

/// The one status line of the Fans block, in the menu and the main window.
struct FanStatusLine: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if let text = model.fanStatusText {
            Text(text)
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
                .help("What the fans are doing and what decided it")
        }
    }
}

// MARK: - Fan problems and saturation (pure decision logic behind the banners)

extension AppModel {
    /// One sentence per fan the helper reports as faulty, in fan order. Empty when all is well.
    static func fanProblemTexts(_ fans: [FanStatus]) -> [String] {
        var texts: [String] = []
        for fan in fans.sorted(by: { $0.index < $1.index }) {
            let n = fan.index + 1
            if let fault = fan.fault, !fault.isEmpty {
                texts.append("Fan \(n): \(fault). The helper holds a safe speed and keeps retrying.")
            }
            if fan.releasePending == true {
                texts.append("Fan \(n): return to system control is pending (the helper holds a safety speed).")
            }
            if fan.fbad == true {
                texts.append("Fan \(n): the SMC reports a fan fault (FBAD); it clears on reboot.")
            }
        }
        return texts
    }

    /// The helper's refusal to take over a fan that macOS stopped at idle. Not an error: FanPilot waits.
    static func isIdleStopRefusal(code: WireErrorCode, message: String) -> Bool {
        code == .modeRejected && message.contains("stopped this fan at idle")
    }
}

/// True once `saturated` has held without a break for `holdSeconds`.
struct SaturationTimer {
    static let holdSeconds: TimeInterval = 180
    private(set) var since: TimeInterval?

    mutating func update(saturated: Bool, now: TimeInterval) -> Bool {
        guard saturated else { since = nil; return false }
        if since == nil { since = now }
        return now - since! >= Self.holdSeconds
    }
}
