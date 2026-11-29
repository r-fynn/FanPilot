import FanPilotControl
import FanPilotHelperCore
import FanPilotKit
import Foundation

/// `fanpilotctl replay`: runs the controller over a recorded bench trace. Read-only: no SMC, no helper.
enum ReplayCommand {
    static func run(_ arguments: [String]) throws -> Int32 {
        var args = arguments
        let battery = CLISupport.takeFlag("--battery", from: &args)
        _ = CLISupport.takeFlag("--honour-idle-stop", from: &args)     // the default now; still accepted
        let honour = !CLISupport.takeFlag("--ignore-idle-stop", from: &args)
        let steps = CLISupport.takeFlag("--steps", from: &args)
        let policyPath = try CLISupport.takeOption("--policy", from: &args)
        guard args.count == 1 else { throw CLISupport.UsageError("replay needs exactly one samples CSV") }

        guard let text = try? String(contentsOfFile: args[0], encoding: .utf8) else {
            throw CLIError(message: "cannot read \(args[0])")
        }
        let samples: [ReplaySample]
        do { samples = try Replay.parseBenchCSV(text) } catch { throw CLIError(message: "\(error)") }
        guard !samples.isEmpty else { throw CLIError(message: "\(args[0]) has no samples") }

        var policy = Policy()
        if let policyPath {
            guard let data = FileManager.default.contents(atPath: policyPath) else {
                throw CLIError(message: "cannot read \(policyPath)")
            }
            do { policy = try JSONDecoder().decode(Policy.self, from: data).normalized() } catch {
                throw CLIError(message: "\(policyPath) is not a policy: \(error)")
            }
        }
        let fanCount = 2
        if Replay.effectivePolicy(policy, fanCount: fanCount).forcedCurve {
            print("note: no fan takes control in the policy; every fan set to Curve")
        }

        let result = Replay.run(samples: samples, policy: policy, powerSource: battery ? .battery : .adapter,
                                fanCount: fanCount, honourIdleStop: honour)
        if steps {
            for step in result.steps {
                let percent = step.percent.map { String(format: "%.0f%%", $0) } ?? "auto"
                print(String(format: "%7.0f  ", step.t) + percent.padding(toLength: 5, withPad: " ", startingAt: 0)
                      + "  " + describe(step.driver))
            }
        }
        let s = result.summary
        let rows: [(String, String)] = [
            ("duration", String(format: "%.0f s", s.durationS)),
            ("power source", battery ? "battery" : "adapter"),
            ("released", String(format: "%.0f s", s.secondsReleased)),
            ("released while warm (>= 70 C)", String(format: "%.0f s", s.secondsReleasedWarm)),
            ("at full speed", String(format: "%.0f s", s.secondsAtFull)),
            ("at or above 90 %", String(format: "%.0f s", s.secondsAtOrAbove90)),
            ("releases", "\(s.releases)"),
            ("seconds to full after load", s.secondsToFullAfterLoad.map { String(format: "%.1f s", $0) } ?? "never"),
            ("mean percent", String(format: "%.1f %%", s.meanPercent)),
        ]
        let width = rows.map(\.0.count).max() ?? 0
        for (name, value) in rows { print(name.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + value) }
        return ExitCode.ok
    }

    private static func describe(_ driver: DemandDriver?) -> String {
        switch driver {
        case nil: return "-"
        case .curve?: return "curve"
        case .target?: return "target"
        case .boost?: return "boost"
        case .battery?: return "battery"
        case .feedforward?: return "feedforward"
        case .ceiling?: return "ceiling"
        case .emergency?: return "emergency"
        case .lost?: return "lost"
        case .thermal?: return "thermal"
        case .danger?: return "danger"
        case .hold?: return "hold"
        case .idleStopped?: return "idle-stop"
        case .idle?: return "idle"
        }
    }
}
