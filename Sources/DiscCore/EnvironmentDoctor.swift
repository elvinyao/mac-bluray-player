import CLibBluray
import CLibMPV
import Foundation

/// Evaluates local Apple Silicon playback, decryption, BD-J Java, and disc-tool readiness.
public struct EnvironmentDoctor: Sendable {
    public init() {}

    /// Linked `libbluray` version reported by C `bd_get_version`.
    public static func linkedLibBlurayVersion() -> String {
        var major: Int32 = 0
        var minor: Int32 = 0
        var micro: Int32 = 0
        bd_get_version(&major, &minor, &micro)
        return "\(major).\(minor).\(micro)"
    }

    /// Linked `libmpv` client API version reported by C `mpv_client_api_version`.
    public static func linkedLibMPVAPIVersion() -> String {
        let raw = mpv_client_api_version()
        let major = (raw >> 16) & 0xFFFF
        let minor = raw & 0xFFFF
        return "\(major).\(minor)"
    }

    /// Parses major JDK version from `java -version` output (e.g. `openjdk version "17.0.13"` or `"1.8.0_422"`).
    public static func parseJavaMajorVersion(from versionOutput: String) -> Int? {
        guard let firstQuote = versionOutput.firstIndex(of: "\"") else { return nil }
        let afterFirst = versionOutput.index(after: firstQuote)
        guard let secondQuote = versionOutput[afterFirst...].firstIndex(of: "\"") else { return nil }
        let versionString = String(versionOutput[afterFirst..<secondQuote])
        let parts = versionString.split(separator: ".")
        guard let first = parts.first, let firstInt = Int(first) else { return nil }
        if firstInt == 1, parts.count > 1, let legacyMajor = Int(parts[1]) {
            return legacyMajor
        }
        return firstInt
    }

    /// Evaluates whether a JDK major version is compatible with `libbluray` BD-J menus.
    /// Java 24+ removed `SecurityManager` (JEP 486), breaking BD-J at runtime.
    public static func evaluateBDJJavaVersion(_ majorVersion: Int?) -> DiagnosticItem {
        guard let major = majorVersion else {
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .info,
                summary: "No JDK detected (optional; only required for BD-J interactive menus)",
                detail: "Install an Apple Silicon arm64 JDK 11 or 17 LTS for BD-J menus. Title Mode does not need Java."
            )
        }
        if major >= 24 {
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .error,
                summary: "Java \(major) breaks libbluray BD-J (SecurityManager removed in Java 24+)",
                detail: "Install arm64 JDK 11 or JDK 17 LTS (e.g. Temurin 17) instead of Java 24+."
            )
        }
        if major >= 8 && major <= 23 {
            let recommended = (major == 11 || major == 17) ? "recommended LTS" : "compatible"
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .ok,
                summary: "Java \(major) detected (\(recommended))",
                detail: "Compatible with libbluray BD-J runtime."
            )
        }
        return DiagnosticItem(
            id: "bdj-java",
            title: "BD-J Java Runtime (Phase 4)",
            severity: .warning,
            summary: "Java \(major) is too old for modern BD-J discs",
            detail: "Install arm64 JDK 11 or JDK 17 LTS."
        )
    }

    /// Runs a fast, non-blocking baseline check suitable for Phase 0 UI and CI smoke tests.
    public func runBaselineChecks() -> [DiagnosticItem] {
        let fm = FileManager.default
        var items: [DiagnosticItem] = []

        #if arch(arm64)
        items.append(
            DiagnosticItem(
                id: "arch",
                title: "Apple Silicon Architecture",
                severity: .ok,
                summary: "Running natively on arm64"
            )
        )
        #else
        items.append(
            DiagnosticItem(
                id: "arch",
                title: "Apple Silicon Architecture",
                severity: .warning,
                summary: "Not running on arm64 (x86_64 / Rosetta detected)",
                detail: "Use native arm64 Homebrew and arm64 MakeMKV libraries for best performance."
            )
        )
        #endif

        items.append(
            DiagnosticItem(
                id: "libmpv",
                title: "libmpv Engine",
                severity: .ok,
                summary: "Linked libmpv client API \(Self.linkedLibMPVAPIVersion())"
            )
        )

        items.append(
            DiagnosticItem(
                id: "libbluray",
                title: "libbluray Library",
                severity: .ok,
                summary: "Linked libbluray \(Self.linkedLibBlurayVersion())"
            )
        )

        let makeMKVExists = fm.fileExists(atPath: DecryptionBridge.defaultMakeMKVLibrary)
        items.append(
            DiagnosticItem(
                id: "makemkv",
                title: "MakeMKV (libmmbd_new)",
                severity: makeMKVExists ? .ok : .warning,
                summary: makeMKVExists
                    ? "Found libmmbd_new.dylib in /Applications/MakeMKV.app"
                    : "Not installed (required for 4K UHD & recommended for latest JP BDs)",
                detail: makeMKVExists
                    ? "Will be bridged via LIBAACS_PATH without .dylib suffix."
                    : "Install MakeMKV.app in /Applications/ for commercial Blu-ray & 4K UHD playback."
            )
        )

        let libaacsExists = fm.fileExists(atPath: DecryptionBridge.defaultHomebrewAACS)
        items.append(
            DiagnosticItem(
                id: "libaacs",
                title: "Open-source libaacs (AACS 1.x)",
                severity: libaacsExists ? .ok : .info,
                summary: libaacsExists
                    ? "Found /opt/homebrew/lib/libaacs.dylib (AACS 1.x fallback ready)"
                    : "Not installed (optional if using MakeMKV)"
            )
        )

        let dvdcssExists = fm.fileExists(atPath: "/opt/homebrew/lib/libdvdcss.2.dylib")
        items.append(
            DiagnosticItem(
                id: "libdvdcss",
                title: "libdvdcss (DVD Region 2 / CSS)",
                severity: dvdcssExists ? .ok : .warning,
                summary: dvdcssExists
                    ? "Found /opt/homebrew/lib/libdvdcss.2.dylib"
                    : "Not found — install via Homebrew for commercial DVD playback"
            )
        )

        return items
    }
}
