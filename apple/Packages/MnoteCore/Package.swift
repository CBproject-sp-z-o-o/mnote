// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MnoteCore",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [.library(name: "MnoteCore", targets: ["MnoteCore"])],
    dependencies: [.package(path: "../MnoteEngine")],
    targets: [
        .target(name: "MnoteCore", dependencies: ["MnoteEngine"]),
        .testTarget(
            name: "MnoteCoreTests", dependencies: ["MnoteCore"],
            // glib in libmnote_ffi needs it; MnoteEngine does not declare it yet.
            linkerSettings: [.linkedLibrary("resolv")]),
    ],
    swiftLanguageModes: [.v6]
)
