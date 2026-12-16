// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChatLingoSharedTests",
    platforms: [.macOS("15.0")],
    dependencies: [.package(name: "ChatLingo", path: "..")],
    targets: [
        .executableTarget(name: "ChatLingoSharedTests", dependencies: [.product(name: "ChatLingoShared", package: "ChatLingo")], path: "Tests/ChatLingoSharedTests")
    ],
    swiftLanguageModes: [.v5]
)
