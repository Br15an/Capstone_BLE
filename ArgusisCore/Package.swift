// swift-tools-version: 6.0
import PackageDescription

// The shared Swift core's patch protocol layer: packet decoding, unit conversion and
// the montage model, with no Bluetooth or UI dependencies, so its tests run on the Mac.
let package = Package(
    name: "ArgusisCore",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "ArgusisCore", targets: ["ArgusisCore"]),
    ],
    targets: [
        .target(name: "ArgusisCore"),
        .testTarget(name: "ArgusisCoreTests", dependencies: ["ArgusisCore"]),
    ]
)
