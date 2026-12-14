// swift-tools-version: 6.2
// mnote — a native macOS/iPadOS port of Rnote. GPL-3.0-or-later.
import PackageDescription

let package = Package(
    name: "MnoteKit",
    platforms: [.macOS("27.0"), .iOS("27.0")],
    products: [
        .library(name: "MnoteKit", targets: ["MnoteCore", "MnoteEngine", "MnoteRender", "MnoteIO"]),
        .executable(name: "mnote-cli", targets: ["mnote-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.6.0"),
    ],
    targets: [
        .target(name: "MnoteCore"),
        .target(name: "MnoteEngine", dependencies: ["MnoteCore"]),
        .target(name: "MnoteRender", dependencies: ["MnoteCore"]),
        .target(name: "MnoteIO", dependencies: ["MnoteCore", "MnoteRender", "MnoteEngine"]),
        .executableTarget(name: "mnote-cli", dependencies: [
            "MnoteCore", "MnoteRender", "MnoteIO",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .testTarget(name: "MnoteCoreTests", dependencies: ["MnoteCore"]),
        .testTarget(name: "MnoteEngineTests", dependencies: ["MnoteEngine"]),
        .testTarget(name: "MnoteRenderTests", dependencies: ["MnoteRender"]),
        .testTarget(name: "MnoteIOTests", dependencies: ["MnoteIO"]),
    ],
    swiftLanguageModes: [.v6]
)
