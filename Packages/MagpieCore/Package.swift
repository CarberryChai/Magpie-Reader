// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let neuTTSPath = packageDir
    .appendingPathComponent("../../Vendor/neutts/runtime")
    .standardizedFileURL
let hasNeuTTS = FileManager.default.fileExists(
    atPath: neuTTSPath.appendingPathComponent("dist/apple/NeuTTS.xcframework").path
)

var packageDependencies: [Package.Dependency] = [
    .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.21"),
]
var targetDependencies: [Target.Dependency] = [
    .product(name: "ZIPFoundation", package: "ZIPFoundation"),
]
if hasNeuTTS {
    packageDependencies.append(.package(path: "../../Vendor/neutts/runtime"))
    targetDependencies.append(.product(name: "NeuTTS", package: "runtime"))
}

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
    dependencies: packageDependencies,
    targets: [
        .target(
            name: "MagpieCore",
            dependencies: targetDependencies,
            resources: [
                .copy("Resources/NeuTTSVoices"),
            ]
        ),
        .testTarget(
            name: "MagpieCoreTests",
            dependencies: ["MagpieCore"]
        ),
    ]
)
