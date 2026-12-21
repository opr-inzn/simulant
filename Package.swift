// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Awake",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Pinned, since the updater decides what code runs on every Mac that has Awake.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .executableTarget(
            name: "Awake",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Awake",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                // build-app.sh puts Sparkle.framework in Contents/Frameworks.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            ]
        )
    ]
)
