// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "open-lid-display",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "OpenLidCore", targets: ["OpenLidCore"]),
        .executable(name: "openlid", targets: ["openlid"]),
    ],
    targets: [
        .target(
            name: "OpenLidCore",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("Foundation"),
            ]
        ),
        .executableTarget(
            name: "openlid",
            dependencies: ["OpenLidCore"],
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("Foundation"),
            ]
        ),
        .testTarget(
            name: "OpenLidCoreTests",
            dependencies: ["OpenLidCore"]
        ),
    ]
)
