import XCTest
@testable import FanPilotKit

final class ThermalSnapshotTests: XCTestCase {
    func testJSONShape() throws {
        let s = ThermalSnapshot(t: 1795960000.12, highest: 63.2, hotset: 66, battery: nil, socW: nil, failsafe: false,
                                fans: [.init(index: 0, rpm: 2600, mode: ThermalSnapshot.Fan.modeName(1), held: true),
                                       .init(index: 1, rpm: 0, mode: ThermalSnapshot.Fan.modeName(3), held: false)],
                                hotsetSensor: "smc:TVD0")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: s.jsonData()) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["version", "t", "highest", "hotset", "hotsetSensor", "battery", "socW", "failsafe", "fans"])
        XCTAssertEqual(obj["version"] as? Int, 1)
        XCTAssertEqual(obj["highest"] as? Double, 63.2)
        XCTAssertEqual(obj["hotsetSensor"] as? String, "smc:TVD0")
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
