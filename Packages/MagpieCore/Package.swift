// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MagpieCore",
    platforms: [
        .iOS("27.0"),
        .macOS("27.0"),
    ],
    products: [
        .library(
            name: "MagpieCore",
            targets: ["MagpieCore"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.21"),
    ],
    targets: [
        .target(
            name: "MagpieCore",
            dependencies: [
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        .testTarget(
            name: "MagpieCoreTests",
            dependencies: ["MagpieCore"]
        ),
    ]
)
