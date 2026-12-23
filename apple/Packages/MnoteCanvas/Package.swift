// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MnoteCanvas",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [.library(name: "MnoteCanvas", targets: ["MnoteCanvas"])],
    dependencies: [.package(path: "../MnoteEngine")],
    targets: [
        .target(
            name: "MnoteCanvas",
            dependencies: [.product(name: "MnoteEngine", package: "MnoteEngine")],
            swiftSettings: [.defaultIsolation(MainActor.self)],
            // Missing from MnoteEngine's linker settings: glib's resolver in libmnote_ffi needs it.
            // Remove once MnoteEngine declares it.
            linkerSettings: [.linkedLibrary("resolv")]
        ),
        .testTarget(
            name: "MnoteCanvasTests",
            dependencies: ["MnoteCanvas"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ],
    swiftLanguageModes: [.v6]
)
