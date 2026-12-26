#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Discovered `libbluray` BD-J JAR artifacts required for Java-based Blu-ray interactive menus.
public struct BDJJarStatus: Sendable, Codable, Equatable {
    public let j2seJarPath: String?
    public let awtJarPath: String?

    public init(j2seJarPath: String?, awtJarPath: String?) {
        self.j2seJarPath = j2seJarPath
        self.awtJarPath = awtJarPath
    }

    public var isComplete: Bool {
        j2seJarPath != nil && awtJarPath != nil
    }

    public var classpath: String? {
        guard let j2seJarPath, let awtJarPath else { return nil }
        return "\(j2seJarPath):\(awtJarPath)"
    }
}

/// Manages `LIBBLURAY_CP` and compatible arm64 JDK 11–23 `JAVA_HOME` injection before opening `bd://menu`.
/// Note: Java 24+ removed `SecurityManager` (JEP 486) and breaks `libbluray` BD-J at runtime.
public struct BDJEnvironmentBridge: Sendable, Equatable {
    public let searchDirectories: [String]
    public let customJavaHome: String?

    public init(
        searchDirectories: [String]? = nil,
        customJavaHome: String? = nil
    ) {
        self.searchDirectories = searchDirectories ?? Self.defaultSearchDirectories()
        self.customJavaHome = customJavaHome
    }

    public static func defaultSearchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var dirs: [String] = []
        if let deps = environment["MAC_BLURAY_DEPS_PREFIX"], !deps.isEmpty {
            dirs.append("\(deps)/share/java")
        }
        if let resourcePath = Bundle.main.resourcePath {
            dirs.append("\(resourcePath)/java")
        }
        dirs.append("/opt/homebrew/share/java")
        dirs.append("/usr/local/share/java")
        return dirs
    }

    /// Scans `searchDirectories` for both `libbluray-j2se-*.jar` and `libbluray-awt-j2se-*.jar`.
    public func discoverJars() -> BDJJarStatus {
        let fm = FileManager.default
        var foundJ2SE: String?
        var foundAWT: String?

        for dir in searchDirectories {
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            let sorted = entries.sorted()
            if foundJ2SE == nil,
               let match = sorted.first(where: { $0.hasPrefix("libbluray-j2se-") && $0.hasSuffix(".jar") }) {
                foundJ2SE = "\(dir)/\(match)"
            }
            if foundAWT == nil,
               let match = sorted.first(where: { $0.hasPrefix("libbluray-awt-j2se-") && $0.hasSuffix(".jar") }) {
                foundAWT = "\(dir)/\(match)"
            }
            if foundJ2SE != nil && foundAWT != nil {
                break
            }
        }
        return BDJJarStatus(j2seJarPath: foundJ2SE, awtJarPath: foundAWT)
    }

    /// Evaluates whether both required BD-J JARs are available on disk.
    public func evaluateJarReadiness() -> DiagnosticItem {
        let status = discoverJars()
        if status.isComplete {
            return DiagnosticItem(
                id: "bdj-jars",
                title: "libbluray BD-J JARs (Phase 4)",
                severity: .ok,
                summary: "检测到 libbluray-j2se 与 libbluray-awt-j2se JAR",
                detail: status.classpath
            )
        }
        return DiagnosticItem(
            id: "bdj-jars",
            title: "libbluray BD-J JARs (Phase 4)",
            severity: .info,
            summary: "未检测到完整的 BD-J JAR（Homebrew 默认 libbluray 不含 Java 菜单包）",
            detail: "标准标题模式无需 JAR；如需 BD-J 交互菜单，请运行 `./scripts/build-deps.sh --with-bdj`（需 arm64 JDK 17 + ant）。"
        )
    }

    /// Applies `LIBBLURAY_CP` and optional `JAVA_HOME` to the current process before `bd://menu`.
    /// Restricted to `@MainActor` because POSIX `setenv` is not thread-safe.
    @MainActor
    public func applyToProcess() {
        #if canImport(Darwin)
        if let cp = discoverJars().classpath {
            setenv("LIBBLURAY_CP", cp, 1)
        }
        if let customJavaHome, !customJavaHome.isEmpty {
            setenv("JAVA_HOME", customJavaHome, 1)
        }
        #endif
    }
}
