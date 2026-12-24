// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TagTeam",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TagTeamCore", targets: ["TagTeamCore"]),
        .executable(name: "tagteam", targets: ["TagTeamCLI"]),
        .executable(name: "TagTeamApp", targets: ["TagTeamApp"])
    ],
    targets: [
        .target(
            name: "TagTeamCore",
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "TagTeamCLI",
            dependencies: ["TagTeamCore"]
        ),
        .executableTarget(
            name: "TagTeamApp",
            dependencies: ["TagTeamCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "TagTeamCoreTests",
            dependencies: ["TagTeamCore"]
        )
    ]
)
