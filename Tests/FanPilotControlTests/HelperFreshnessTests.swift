import XCTest
@testable import FanPilotControl

final class HelperFreshnessTests: XCTestCase {
    private let compat = ["31abbd9", "9f28b88"]

    private func stale(_ build: String?, app: String = "31abbd9", _ list: [String]? = nil) -> Bool {
        HelperFreshness.isStale(app: app, helperBuild: build, compatible: list ?? compat)
    }

    func testEqualIsFresh() { XCTAssertFalse(stale("31abbd9")) }
    func testCompatibleOlderCommitIsFresh() { XCTAssertFalse(stale("9f28b88")) }
    func testIncompatibleIsStale() { XCTAssertTrue(stale("bd7f032")) }
    func testDirtyHelperIsStaleUnlessExact() {
        XCTAssertTrue(stale("9f28b88-dirty"))
        XCTAssertFalse(stale("31abbd9-dirty", app: "31abbd9-dirty"))
    }
    func testEmptyListFallsBackToEquality() {
        XCTAssertTrue(stale("9f28b88", []))
        XCTAssertFalse(stale("31abbd9", []))
    }
    func testMissingBuildIsStale() { XCTAssertTrue(stale(nil)) }
    func testDevEarlyOuts() {
        XCTAssertFalse(stale("bd7f032", app: "dev"))
        XCTAssertFalse(stale("dev"))
    }
    func testPrefixToleratesAbbrevLength() { XCTAssertFalse(stale("9f28b88a1")) }
}
