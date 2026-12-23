// swift-tools-version: 6.2
import PackageDescription

// Run tools/build-xcframework.sh first: it makes artifacts/MnoteFFI.xcframework (a link into
// build/) and Sources/MnoteBindings/mnote_ffi.swift.

// What `rustc --print native-static-libs` reports for libmnote_ffi.a.
let linkerSettings: [LinkerSetting] = [
    .linkedLibrary("z"),
    .linkedLibrary("xml2"),
    .linkedLibrary("iconv"),
    .linkedLibrary("resolv"),
    .linkedLibrary("objc"),
    .linkedLibrary("c++"),
    .linkedFramework("CoreFoundation"),
    .linkedFramework("CoreGraphics"),
    .linkedFramework("CoreText"),
    .linkedFramework("Foundation"),
    .linkedFramework("Security"),
    .linkedFramework("AppKit", .when(platforms: [.macOS])),
    .linkedFramework("Carbon", .when(platforms: [.macOS])),
    .linkedFramework("UIKit", .when(platforms: [.iOS])),
]

let package = Package(
    name: "MnoteEngine",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [.library(name: "MnoteEngine", targets: ["MnoteEngine"])],
    targets: [
        .binaryTarget(name: "MnoteFFI", path: "artifacts/MnoteFFI.xcframework"),
        // Generated code. Nonisolated: it is called from any thread.
        .target(
            name: "MnoteBindings",
            dependencies: ["MnoteFFI"],
            swiftSettings: [.defaultIsolation(nil)],
            linkerSettings: linkerSettings
        ),
        .target(
            name: "MnoteEngine",
            dependencies: ["MnoteBindings", "MnoteFFI"],
            swiftSettings: [.defaultIsolation(nil)]
        ),
        .testTarget(name: "MnoteEngineTests", dependencies: ["MnoteEngine"]),
    ],
    swiftLanguageModes: [.v6]
)
