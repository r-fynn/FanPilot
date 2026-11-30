import XCTest
import FanPilotKit
@testable import FanPilotControl

/// Replay of a synthetic 10-minute local-LLM session through the controller with the shipped
/// defaults (Curve mode, ceiling 70 %), on an M4 Pro-like sensor set: filtered keys carry float
/// noise, raw hotspot keys sit on the 1/64 C grid 8-14 C above them.
///
///     t = 0 ..< 10 s    a short burst (prompt processing): filtered 62 C, 25 W
///     t = 10 ..< 60 s   idle: filtered 28 C, 5 W (the curve wants nothing)
///     t = 60 ..< 600 s  sustained generation: filtered 88-94.5 C, 40 W; battery warming 33 -> 36 C
final class SustainedLoadTests: XCTestCase {
    private struct Sample {
        var t: Int
        var filteredMax: Double
        var rawMax: Double
        var output: ControllerOutput
    }

    private static let failsafeC = 100.0     // the helper's trigger on this Mac

    private func reading(_ key: String, _ area: SensorArea, _ value: Double) -> SensorReading {
        SensorReading(sensor: .smc(key: key, name: key, area: area), value: value, valid: Constants.isValidTemperature(value))
    }

    /// A value guaranteed off the 1/64 C grid (a filtered key).
    private func filtered(_ value: Double) -> Double {
        let snapped = (value * 64).rounded() / 64
        return snapped + 0.0071
    }

    /// A value exactly on the 1/64 C grid (a raw digital thermal sensor).
    private func raw(_ value: Double) -> Double { (value * 64).rounded() / 64 }

    /// The slow timings this trace was written against (20 s engage delay, 12 s ramp up). The shipped
    /// defaults are now quick; the power floor is off so the 10 s burst is judged by the delay alone.
    private static var pinnedBoost: BoostSettings {
        var b = BoostSettings()
        b.engageDelaySeconds = 20
        b.rampUpSeconds = 12
        return b
    }

    private func run() -> [Sample] {
        var rng = SeededRNG(seed: 0x11A1)
        var policy = Policy()
        policy.setMode(.curve, fanCount: 2)
        policy.maxAutoPercent = 70
        policy.boost = Self.pinnedBoost
        policy.powerFloor.enabled = false
        var h = Harness(policy: policy, fans: TestFans.inputs(actual: 1350))
        h.controller = FanController(configuration: .init(failsafeTempC: Self.failsafeC))

        var samples: [Sample] = []
        for t in 0..<600 {
            let base: Double
            let power: Double
            switch t {
            case 0..<10: base = 62; power = 25
            case 10..<60: base = 28; power = 5
            default:
                // Slow swing plus jitter, kept below failsafe - 5 (95 C).
                base = 91.25 + 3.0 * sin(Double(t) / 23) + Double.random(in: -0.25...0.25, using: &rng)
                power = 40
            }
            let cores = (0..<4).map { i in filtered(base - Double(i) * 1.5 + Double.random(in: -0.4...0.4, using: &rng)) }
            let hotspots = (0..<3).map { _ in raw(base + Double.random(in: 8...14, using: &rng)) }
            let batteryC = (33 + 3 * Double(t) / 600 * 10).rounded() / 10           // 0.1 C grid

            var readings = cores.enumerated().map { reading("Tp0\($0.offset)", .cpu, $0.element) }
            readings += hotspots.enumerated().map { reading("Tpx\($0.offset)", .cpu, $0.element) }
            readings.append(reading("TB0T", .battery, batteryC))
            let temps = TemperatureInputs(readings: readings, sampledAt: Double(t), shiftRawHotspots: true)

            h.powerW = power
            let out = h.step(to: Double(t), temps: temps)
            samples.append(Sample(t: t, filteredMax: cores.max()!, rawMax: hotspots.max()!, output: out))
        }
        return samples
    }

    func testTenMinutesOfLLMLoad() {
        let samples = run()
        let defaults = Self.pinnedBoost
        let spans: [Int: Double] = [0: 5349 - 1350, 1: 5777 - 1350]
        let ceilings: [Int: Double] = [0: 1350 + 0.7 * spans[0]!, 1: 1350 + 0.7 * spans[1]!]

        // The trace is meaningful: raw hotspots alone would have crossed the emergency line.
        XCTAssertGreaterThan(samples.map(\.rawMax).max()!, Self.failsafeC - 5)
        XCTAssertLessThan(samples.map(\.filteredMax).max()!, Self.failsafeC - 5)

        var last: [Int: Double] = [:]
        var takenOverAt: Int?
        for s in samples {
            XCTAssertFalse(s.output.emergency, "t=\(s.t): filtered max \(s.filteredMax) is below failsafe - 5")
            for d in s.output.directives {
                switch d.command {
                case .rpm(let rpm):
                    if takenOverAt == nil { takenOverAt = s.t }
                    XCTAssertLessThanOrEqual(rpm, ceilings[d.fanIndex]! + 1, "t=\(s.t) fan \(d.fanIndex): ceiling")
                    if let previous = last[d.fanIndex] {
                        let span = spans[d.fanIndex]!
                        XCTAssertLessThanOrEqual(rpm - previous, span / defaults.rampUpSeconds + 2, "t=\(s.t) up")
                        XCTAssertLessThanOrEqual(previous - rpm, span / defaults.rampDownSeconds + 2, "t=\(s.t) down")
                    }
                    last[d.fanIndex] = rpm
                case .auto:
                    if s.t < 60 { break }
                    if let takenOverAt, s.t > takenOverAt {
                        XCTFail("t=\(s.t) fan \(d.fanIndex): released to auto during sustained load")
                    }
                    last[d.fanIndex] = nil
                }
            }
            if s.t < 60 {
                XCTAssertEqual(s.output.directives.map(\.command), [.auto, .auto],
                               "t=\(s.t): the 10 s burst stays with the system")
            }
        }
        // Sustained demand takes over once it has lasted the engage delay.
        XCTAssertEqual(takenOverAt, 60 + Int(defaults.engageDelaySeconds))
        XCTAssertEqual(samples.last?.output.driver(forFan: 0), .ceiling(percent: 70))
        XCTAssertEqual(samples.last?.output.directive(forFan: 0)?.command, .rpm(ceilings[0]!.rounded()))
    }
}
