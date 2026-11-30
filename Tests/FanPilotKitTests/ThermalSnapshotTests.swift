import XCTest
@testable import FanPilotKit

final class ThermalSnapshotTests: XCTestCase {
    func testJSONShape() throws {
        let s = ThermalSnapshot(t: 1795960000.12, highest: 63.2, hotset: 66, battery: nil, socW: nil, failsafe: false,
                                fans: [.init(index: 0, rpm: 2600, mode: ThermalSnapshot.Fan.modeName(1), held: true),
                                       .init(index: 1, rpm: 0, mode: ThermalSnapshot.Fan.modeName(3), held: false)],
                                hotsetSensor: "smc:TVD0")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: s.jsonData()) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["version", "t", "highest", "hotset", "hotsetSensor", "battery", "socW", "failsafe", "fans", "dieMax", "tvd0", "tcmb", "rawHotspotMax", "tvmr", "tvmrLower", "hotsetEffective", "hotsetRawC", "hotsetSampledAt", "hotsetFallback", "pacingC", "pacingSensor"])
        XCTAssertEqual(obj["version"] as? Int, 2)
        XCTAssertEqual(obj["highest"] as? Double, 63.2)
        XCTAssertEqual(obj["hotsetSensor"] as? String, "smc:TVD0")
        XCTAssertEqual(obj["hotsetEffective"] as? Double, 66)
        XCTAssertEqual(obj["hotsetFallback"] as? Bool, false)
        for key in ["pacingC", "pacingSensor", "dieMax", "tvd0", "tcmb", "rawHotspotMax", "tvmr", "tvmrLower", "hotsetRawC", "hotsetSampledAt"] {
            XCTAssertTrue(obj[key] is NSNull, key)
        }
        XCTAssertTrue(obj["battery"] is NSNull)
        XCTAssertTrue(obj["socW"] is NSNull)
        XCTAssertEqual(obj["failsafe"] as? Bool, false)
        let fans = try XCTUnwrap(obj["fans"] as? [[String: Any]])
        XCTAssertEqual(fans[0]["mode"] as? String, "manual")
        XCTAssertEqual(fans[0]["held"] as? Bool, true)
        XCTAssertEqual(fans[0]["rpm"] as? Double, 2600)
        XCTAssertEqual(fans[1]["mode"] as? String, "idle stop")
        XCTAssertEqual(ThermalSnapshot.Fan.modeName(0), "auto")
        XCTAssertEqual(ThermalSnapshot.Fan.modeName(9), "unknown")
        let unknown = ThermalSnapshot(t: 1, highest: nil, hotset: nil, battery: nil, socW: nil, failsafe: false, fans: [])
        let unknownObj = try XCTUnwrap(JSONSerialization.jsonObject(with: unknown.jsonData()) as? [String: Any])
        XCTAssertTrue(unknownObj["hotsetSensor"] is NSNull)
    }

    func testV2MeasurementsEncodeValuesAndNonFiniteAsNull() throws {
        var s = ThermalSnapshot(t: 123, highest: 90, hotset: 95, battery: nil, socW: nil,
                                failsafe: true, fans: [], hotsetSensor: "smc:TCMz")
        s.dieMax = 90; s.tvd0 = 91; s.tcmb = 92; s.rawHotspotMax = 115
        s.tvmr = 107; s.tvmrLower = 68; s.hotsetRawC = 115; s.hotsetSampledAt = 122
        s.hotsetFallback = true
        s.pacingC = 92; s.pacingSensor = "smc:TCMb"
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: s.jsonData()) as? [String: Any])
        for (key, value) in ["dieMax": 90.0, "tvd0": 91, "tcmb": 92, "rawHotspotMax": 115,
                             "tvmr": 107, "tvmrLower": 68, "hotsetEffective": 95,
                             "hotsetRawC": 115, "hotsetSampledAt": 122] {
            XCTAssertEqual(obj[key] as? Double, value, key)
        }
        XCTAssertEqual(obj["hotsetFallback"] as? Bool, true)
        XCTAssertEqual(obj["pacingC"] as? Double, 92)
        XCTAssertEqual(obj["pacingSensor"] as? String, "smc:TCMb")
        s.pacingC = .nan
        s.dieMax = .nan; s.tvmr = .infinity; s.hotsetSampledAt = -.infinity
        let invalid = try XCTUnwrap(JSONSerialization.jsonObject(with: s.jsonData()) as? [String: Any])
        for key in ["pacingC", "dieMax", "tvmr", "hotsetSampledAt"] { XCTAssertTrue(invalid[key] is NSNull) }
    }

    func testAtomicWriteReplacesFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tsnap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("thermal-snapshot.json")
        try ThermalSnapshot.write(Data("{\"a\":1}".utf8), to: url)
        try ThermalSnapshot.write(Data("{\"a\":2}".utf8), to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{\"a\":2}")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["thermal-snapshot.json"])
    }
}
