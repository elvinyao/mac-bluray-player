import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Configures `libbluray`'s native `LIBAACS_PATH` and `LIBBDPLUS_PATH` environment variables
/// before calling `bd_open()` or initializing `libmpv`.
///
/// IMPORTANT: On macOS, `libbluray`'s `src/file/dl_posix.c` unconditionally appends `".dylib"`
/// to the path returned by `getenv("LIBAACS_PATH")` / `getenv("LIBBDPLUS_PATH")`. Passing a path
/// that already ends with `.dylib` results in `.dylib.dylib` and silently fails to load.
public struct DecryptionBridge: Sendable, Equatable {
    public static let defaultMakeMKVLibrary = "/Applications/MakeMKV.app/Contents/lib/libmmbd_new.dylib"
    public static let defaultHomebrewAACS = "/opt/homebrew/lib/libaacs.dylib"
    public static let defaultHomebrewBDPlus = "/opt/homebrew/lib/libbdplus.dylib"

    public let backend: DecryptionBackend
    public let makeMKVLibraryPath: String
    public let homebrewAACSPath: String
    public let homebrewBDPlusPath: String?

    public init(
        backend: DecryptionBackend = .makeMKV,
        makeMKVLibraryPath: String = DecryptionBridge.defaultMakeMKVLibrary,
        homebrewAACSPath: String = DecryptionBridge.defaultHomebrewAACS,
        homebrewBDPlusPath: String? = nil
    ) {
        self.backend = backend
        self.makeMKVLibraryPath = makeMKVLibraryPath
        self.homebrewAACSPath = homebrewAACSPath
        self.homebrewBDPlusPath = homebrewBDPlusPath
    }

    /// Strips a trailing `.dylib` extension as required by `libbluray`'s `dl_posix.c` on Darwin.
    public static func stripDylibSuffix(_ path: String) -> String {
        if path.lowercased().hasSuffix(".dylib") {
            return String(path.dropLast(".dylib".count))
        }
        return path
    }

    /// Computes the exact environment variable pairs to apply before `libbluray` / `libmpv` opens a disc.
    /// `nil` values mean the variable should be unset.
    public func resolvedEnvironment() -> (libaacsPath: String?, libbdplusPath: String?) {
        switch backend {
        case .makeMKV:
            let normalized = Self.stripDylibSuffix(makeMKVLibraryPath)
            return (libaacsPath: normalized, libbdplusPath: normalized)
        case .libaacs:
            let aacs = Self.stripDylibSuffix(homebrewAACSPath)
            let bdplus = homebrewBDPlusPath.map(Self.stripDylibSuffix)
            return (libaacsPath: aacs, libbdplusPath: bdplus)
        case .none:
            return (libaacsPath: nil, libbdplusPath: nil)
        }
    }

    /// Appends `.dylib` when omitted so callers can inspect the real Mach-O file on disk.
    public static func dylibFilePath(for path: String) -> String {
        path.lowercased().hasSuffix(".dylib") ? path : "\(path).dylib"
    }

    /// Verifies that an existing external dylib contains a native `arm64` Mach-O slice.
    /// Returns `true` when the file does not exist on disk (preserving normal missing-library handling),
    /// and `false` when the file exists but is unreadable/corrupt or lacks an `arm64` slice.
    public static func isArm64CompatibleIfPresent(atPath path: String) -> Bool {
        let filePath = dylibFilePath(for: path)
        guard FileManager.default.fileExists(atPath: filePath) else {
            return true
        }
        return MachOInspector.architectures(atPath: filePath).contains(.arm64)
    }

    /// Returns `true` if all configured external libraries that exist on disk include an `arm64` slice.
    public func validateArm64() -> Bool {
        let env = resolvedEnvironment()
        if let aacs = env.libaacsPath, !Self.isArm64CompatibleIfPresent(atPath: aacs) {
            return false
        }
        if let bdplus = env.libbdplusPath, !Self.isArm64CompatibleIfPresent(atPath: bdplus) {
            return false
        }
        return true
    }

    /// Applies `LIBAACS_PATH` and `LIBBDPLUS_PATH` to the current process environment.
    /// Restricted to `@MainActor` because POSIX `setenv`/`unsetenv` is not thread-safe,
    /// caches applied values to avoid redundant mutations, and rejects existing non-`arm64` dylibs.
    @MainActor
    public func applyToProcess() {
        let env = resolvedEnvironment()
        let safeAACS = env.libaacsPath.flatMap { Self.isArm64CompatibleIfPresent(atPath: $0) ? $0 : nil }
        let safeBDPlus = env.libbdplusPath.flatMap { Self.isArm64CompatibleIfPresent(atPath: $0) ? $0 : nil }
        ProcessEnvironmentStore.shared.apply(key: "LIBAACS_PATH", value: safeAACS)
        ProcessEnvironmentStore.shared.apply(key: "LIBBDPLUS_PATH", value: safeBDPlus)
    }
}
