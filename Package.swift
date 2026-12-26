// swift-tools-version: 5.10

import Foundation
import PackageDescription

let env = ProcessInfo.processInfo.environment

/// Resolves the native C library prefix in priority order:
/// 1. `MAC_BLURAY_DEPS_PREFIX` (custom Phase 1/3 libmpv + libbluray build)
/// 2. `HOMEBREW_PREFIX`
/// 3. `/opt/homebrew` (Apple Silicon default)
/// 4. `/usr/local` (Intel fallback)
let nativePrefix: String = {
    if let custom = env["MAC_BLURAY_DEPS_PREFIX"], !custom.isEmpty {
        return custom
    }
    if let brew = env["HOMEBREW_PREFIX"], !brew.isEmpty {
        return brew
    }
    if FileManager.default.fileExists(atPath: "/opt/homebrew/include") {
        return "/opt/homebrew"
    }
    return "/usr/local"
}()

let nativeIncludePath = "\(nativePrefix)/include"
let nativeLibPath = "\(nativePrefix)/lib"

let nativeSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-Xcc", "-I\(nativeIncludePath)"])
]

let nativeLibLinkerSettings: [LinkerSetting] = [
    .unsafeFlags(["-L\(nativeLibPath)"])
]

let nativeFinalLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-L\(nativeLibPath)",
        "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
        "-Xlinker", "-rpath", "-Xlinker", nativeLibPath
    ])
]

let package = Package(
    name: "MacBluRayPlayer",
    platforms: [
        .macOS("15.0")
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
            providers: [
                .brew(["mpv"])
            ]
        ),
        .systemLibrary(
            name: "CLibBluray",
            providers: [
                .brew(["libbluray"])
            ]
        ),
        .target(
            name: "DiscCore",
            dependencies: [
                "CLibBluray",
                "CLibMPV"
            ],
            swiftSettings: nativeSwiftSettings,
            linkerSettings: nativeLibLinkerSettings + [
                .linkedFramework("DiskArbitration")
            ]
        ),
        .target(
            name: "PlayerEngine",
            dependencies: [
                "CLibMPV",
                "DiscCore"
            ],
            swiftSettings: nativeSwiftSettings + [
                .unsafeFlags(["-Xcc", "-DGL_SILENCE_DEPRECATION"])
            ],
            linkerSettings: nativeLibLinkerSettings + [
                .linkedFramework("OpenGL"),
                .linkedFramework("IOKit"),
                .linkedFramework("MediaPlayer")
            ]
        ),
        .target(
            name: "DiscTools",
            dependencies: [
                "DiscCore"
            ],
            swiftSettings: nativeSwiftSettings,
            linkerSettings: nativeLibLinkerSettings
        ),
        .executableTarget(
            name: "MacBluRayPlayerApp",
            dependencies: [
                "DiscCore",
                "PlayerEngine",
                "DiscTools"
            ],
            exclude: [
                "Resources/Info.plist",
                "Resources/MacBluRayPlayer.entitlements"
            ],
            swiftSettings: nativeSwiftSettings,
            linkerSettings: nativeFinalLinkerSettings
        ),
        .testTarget(
            name: "DiscCoreTests",
            dependencies: [
                "DiscCore",
                "PlayerEngine",
                "DiscTools"
            ],
            swiftSettings: nativeSwiftSettings,
            linkerSettings: nativeFinalLinkerSettings
        )
    ]
)
