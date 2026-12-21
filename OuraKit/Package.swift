// swift-tools-version:6.0
// Shared core for Local Ring: BLE wire protocol, history sync, event decoders,
// local SQLite event store, daily summaries, activity calibration, and widget snapshot.
import PackageDescription

let package = Package(
    name: "OuraKit",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [.library(name: "OuraKit", targets: ["OuraKit"])],
    targets: [
        .target(name: "OuraKit"),
        .testTarget(name: "OuraKitTests", dependencies: ["OuraKit"]),
    ],
    // The BLE link blocks a private worker queue on an NSCondition.
    swiftLanguageModes: [.v5]
)
