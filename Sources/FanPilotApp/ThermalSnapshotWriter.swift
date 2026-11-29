import FanPilotKit
import Foundation

/// Writes `ThermalSnapshot` off the main thread; a failing disk is logged once, not every tick.
final class ThermalSnapshotWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "fanpilot.thermal-snapshot", qos: .utility)
    private let url = ThermalSnapshot.defaultURL
    private var loggedFailure = false   // queue-confined

    func write(_ snapshot: ThermalSnapshot) {
        let data = snapshot.jsonData()
        queue.async { [self] in
            do {
                try ThermalSnapshot.write(data, to: url)
                loggedFailure = false
            } catch {
                guard !loggedFailure else { return }
                loggedFailure = true
                NSLog("FanPilot: could not write thermal snapshot: \(error)")
            }
        }
    }
}
