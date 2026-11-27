// swift-tools-version:5.10
// Runs FanPilot's XCTest suite without Xcode (Command Line Tools ship Swift Testing but not XCTest):
// a minimal XCTest stand-in plus a test registry generated from Tests/. Use ./run.sh.
import PackageDescription

let testTargets = ["FanPilotKitTests", "FanPilotSensorsTests", "FanPilotControlTests", "FanPilotHelperCoreTests"]
let deps: [String: [Target.Dependency]] = [
    "FanPilotKitTests": [.product(name: "FanPilotKit", package: "FanPilot")],
    "FanPilotSensorsTests": [.product(name: "FanPilotSensors", package: "FanPilot"), .product(name: "FanPilotKit", package: "FanPilot")],
    "FanPilotControlTests": [.product(name: "FanPilotControl", package: "FanPilot"), .product(name: "FanPilotKit", package: "FanPilot")],
    "FanPilotHelperCoreTests": [.product(name: "FanPilotHelperCore", package: "FanPilot"), .product(name: "FanPilotKit", package: "FanPilot"), .product(name: "FanPilotSensors", package: "FanPilot")],
]

let package = Package(
    name: "FanPilotTestRunner",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "FanPilot", path: "../..")],
    targets: [
        .target(name: "XCTest"),
        .executableTarget(name: "Runner", dependencies: ["XCTest"] + testTargets.map { .target(name: $0) }),
    ] + testTargets.map { .target(name: $0, dependencies: ["XCTest"] + deps[$0]!) },
    swiftLanguageVersions: [.v5]
)
