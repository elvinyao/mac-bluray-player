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

    /// Applies `LIBAACS_PATH` and `LIBBDPLUS_PATH` to the current process environment.
    /// Restricted to `@MainActor` because POSIX `setenv`/`unsetenv` is not thread-safe.
    @MainActor
    public func applyToProcess() {
        let env = resolvedEnvironment()
        Self.setOrUnset(key: "LIBAACS_PATH", value: env.libaacsPath)
        Self.setOrUnset(key: "LIBBDPLUS_PATH", value: env.libbdplusPath)
    }

    @MainActor
    private static func setOrUnset(key: String, value: String?) {
        #if canImport(Darwin)
        if let value, !value.isEmpty {
            setenv(key, value, 1)
        } else {
            unsetenv(key)
        }
        #endif
    }
}
