// swift-tools-version: 5.10

import PackageDescription

let package = Package(
    name: "MacBluRayPlayer",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "DiscCore", targets: ["DiscCore"]),
        .library(name: "PlayerEngine", targets: ["PlayerEngine"]),
        .library(name: "DiscTools", targets: ["DiscTools"]),
        .executable(name: "MacBluRayPlayer", targets: ["MacBluRayPlayerApp"])
    ],
    targets: [
        .systemLibrary(
            name: "CLibMPV",
            pkgConfig: "mpv",
            providers: [
                .brew(["mpv"])
            ]
        ),
        .systemLibrary(
            name: "CLibBluray",
            pkgConfig: "libbluray",
            providers: [
                .brew(["libbluray"])
            ]
        ),
        .target(
            name: "DiscCore",
            dependencies: [
                "CLibBluray",
                "CLibMPV"
            ]
        ),
        .target(
            name: "PlayerEngine",
            dependencies: [
                "CLibMPV",
                "DiscCore"
            ]
        ),
        .target(
            name: "DiscTools",
            dependencies: [
                "DiscCore"
            ]
        ),
        .executableTarget(
            name: "MacBluRayPlayerApp",
            dependencies: [
                "DiscCore",
                "PlayerEngine",
                "DiscTools"
            ],
            exclude: [
                "Resources/Info.plist"
            ]
        ),
        .testTarget(
            name: "DiscCoreTests",
            dependencies: [
                "DiscCore",
                "PlayerEngine",
                "DiscTools"
            ]
        )
    ]
)
