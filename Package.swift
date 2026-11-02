// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "EZRec",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "EZRec",
            path: "Sources/EZRec",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
