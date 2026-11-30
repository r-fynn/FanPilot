import Foundation

/// The file other tools read for a fresh chip/battery temperature without calling the helper:
/// `~/Library/Application Support/FanPilot/thermal-snapshot.json`, rewritten every control tick.
/// Fields that are unknown encode as JSON null.
public struct ThermalSnapshot: Equatable, Sendable {
    public struct Fan: Equatable, Sendable {
        public var index: Int
        public var rpm: Double
        /// "auto", "manual", "idle stop" or "unknown".
        public var mode: String
        /// The helper holds this fan (guard hold) at maximum.
        public var held: Bool

        public init(index: Int, rpm: Double, mode: String, held: Bool) {
            self.index = index
            self.rpm = rpm
            self.mode = mode
            self.held = held
        }

        public static func modeName(_ byte: Int) -> String {
            switch byte {
            case 0: return "auto"
            case 1: return "manual"
            case FanStatus.idleStopMode: return "idle stop"
            default: return "unknown"
            }
        }
    }

    public var t: Double
    public var highest: Double?
    public var hotset: Double?
    /// Id of the sensor behind `hotset` (`smc:TVD0`), nil if unknown.
    public var hotsetSensor: String?
    /// Fresh ordinary CPU/GPU/SoC and explicit chip rails, with raw hotspots excluded.
    public var pacingC: Double?
    public var pacingSensor: String?
    public var dieMax: Double?
    public var tvd0: Double?
    public var tcmb: Double?
    public var rawHotspotMax: Double?
    public var tvmr: Double?
    public var tvmrLower: Double?
    public var hotsetEffective: Double? { hotset }
    public var hotsetRawC: Double?
    public var hotsetSampledAt: Double?
    public var hotsetFallback: Bool = false
    public var battery: Double?
    public var socW: Double?
    public var failsafe: Bool
    public var fans: [Fan]

    public init(t: Double, highest: Double?, hotset: Double?, battery: Double?, socW: Double?,
                failsafe: Bool, fans: [Fan], hotsetSensor: String? = nil,
                pacingC: Double? = nil, pacingSensor: String? = nil) {
        self.t = t
        self.highest = highest
        self.hotset = hotset
        self.hotsetSensor = hotsetSensor
        self.pacingC = pacingC
        self.pacingSensor = pacingSensor
        self.battery = battery
        self.socW = socW
        self.failsafe = failsafe
        self.fans = fans
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FanPilot/thermal-snapshot.json")
    }

    /// Compatibility fields plus v2 measurements: `{"version":2,"t":...,"highest":...,"hotset":...,"hotsetSensor":...,"battery":...,"socW":...,"failsafe":...,"fans":[...]}`
    /// with nulls for unknown values (non-finite numbers count as unknown).
    public func jsonData() -> Data {
        func num(_ v: Double?) -> Any {
            guard let v, v.isFinite else { return NSNull() }
            return v
        }
        let object: [String: Any] = [
            "version": 2,
            "pacingC": num(pacingC), "pacingSensor": pacingSensor ?? NSNull(),
            "dieMax": num(dieMax), "tvd0": num(tvd0), "tcmb": num(tcmb),
            "rawHotspotMax": num(rawHotspotMax), "tvmr": num(tvmr), "tvmrLower": num(tvmrLower),
            "hotsetEffective": num(hotsetEffective), "hotsetRawC": num(hotsetRawC),
            "hotsetSampledAt": num(hotsetSampledAt), "hotsetFallback": hotsetFallback,
            "t": num(t),
            "highest": num(highest),
            "hotset": num(hotset),
            "hotsetSensor": hotsetSensor ?? NSNull(),
            "battery": num(battery),
            "socW": num(socW),
            "failsafe": failsafe,
            "fans": fans.map { ["index": $0.index, "rpm": num($0.rpm), "mode": $0.mode, "held": $0.held] as [String: Any] },
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    /// Writes to a temp file in the same directory, then renames over `url` (atomic for readers).
    public static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(ProcessInfo.processInfo.processIdentifier).tmp")
        try data.write(to: temp)
        if rename(temp.path, url.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
