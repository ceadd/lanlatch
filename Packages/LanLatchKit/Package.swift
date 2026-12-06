// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "LanLatchKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "LanLatchCore", targets: ["LanLatchCore"]),
        .library(name: "LanLatchSystem", targets: ["LanLatchSystem"]),
    ],
    targets: [
        .target(name: "LanLatchCore"),
        .target(name: "LanLatchSystem", dependencies: ["LanLatchCore"],
                linkerSettings: [.linkedFramework("NetFS")]),
        .testTarget(name: "LanLatchCoreTests", dependencies: ["LanLatchCore"]),
        .testTarget(name: "LanLatchSystemTests", dependencies: ["LanLatchSystem", "LanLatchCore"]),
    ],
    swiftLanguageModes: [.v6]
)
