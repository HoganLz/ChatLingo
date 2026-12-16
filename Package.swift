// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChatLingo",
    platforms: [
        .macOS("15.0")
    ],
    products: [
        .library(name: "ChatLingoShared", targets: ["ChatLingoShared"]),
        .executable(name: "ChatLingoSharedCommand", targets: ["ChatLingoSharedCommand"]),
        .library(
            name: "ChatLingoCore",
            targets: ["ChatLingoCore"]
        ),
        .executable(
            name: "ChatLingo",
            targets: ["ChatLingo"]
        ),
        .executable(
            name: "AccessibilityProbe",
            targets: ["AccessibilityProbe"]
        ),
        .executable(
            name: "ChatLingoSelfTest",
            targets: ["ChatLingoSelfTest"]
        )
    ],
    targets: [
        .target(
            name: "ChatLingoShared",
            path: "Shared",
            linkerSettings: [.linkedFramework("NaturalLanguage", .when(platforms: [.macOS]))]
        ),
        .executableTarget(name: "ChatLingoSharedCommand", dependencies: ["ChatLingoShared"], path: "SharedCommand"),
        .target(
            name: "ChatLingoCore",
            dependencies: ["ChatLingoShared"],
            path: "ChatLingo",
            exclude: ["App"],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "ChatLingo",
            dependencies: ["ChatLingoCore"],
            path: "ChatLingo/App"
        ),
        .executableTarget(
            name: "AccessibilityProbe",
            dependencies: ["ChatLingoCore"],
            path: "Probe"
        ),
        .executableTarget(
            name: "ChatLingoSelfTest",
            dependencies: ["ChatLingoCore"],
            path: "SelfTest"
        ),
        .testTarget(
            name: "ChatLingoTests",
            dependencies: ["ChatLingoCore"],
            path: "Tests/ChatLingoTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
