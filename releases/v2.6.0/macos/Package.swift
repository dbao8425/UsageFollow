// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "UsageFollow",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "UsageFollow",
            path: "Sources/UsageFollow",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
