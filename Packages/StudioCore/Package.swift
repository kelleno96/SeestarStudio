// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "StudioCore", targets: ["StudioCore"])],
    targets: [
        .target(
            name: "StudioCore",
            resources: [.copy("Resources")],
            swiftSettings: [.unsafeFlags(["-Ounchecked"])],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(name: "studio-cli", dependencies: ["StudioCore"], swiftSettings: [.unsafeFlags(["-Ounchecked"])]),
        .testTarget(name: "StudioCoreTests", dependencies: ["StudioCore"]),
    ],
    swiftLanguageModes: [.v5]
)
