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

    /// True only when both `libbluray-j2se-*.jar` and `libbluray-awt-j2se-*.jar` exist in the same directory.
    public var isComplete: Bool {
        guard let j2seJarPath, let awtJarPath else { return false }
        let j2seDir = URL(fileURLWithPath: j2seJarPath).deletingLastPathComponent().standardizedFileURL
        let awtDir = URL(fileURLWithPath: awtJarPath).deletingLastPathComponent().standardizedFileURL
        return j2seDir == awtDir
    }

    /// Value for `LIBBLURAY_CP`: upstream `libbluray` (`bdj.c:_find_libbluray_jar`) expects a single
    /// `libbluray-j2se-*.jar` file path (never a colon-joined `j2se:awt` string) and loads the sibling
    /// `libbluray-awt-j2se-*.jar` from the same directory.
    public var libblurayCPPath: String? {
        guard isComplete else { return nil }
        return j2seJarPath
    }

    /// Single-path `LIBBLURAY_CP` value (`j2seJarPath`) when both required JARs exist in the same directory.
    public var classpath: String? {
        libblurayCPPath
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
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) -> [String] {
        var dirs: [String] = []
        if let deps = environment["MAC_BLURAY_DEPS_PREFIX"], !deps.isEmpty {
            dirs.append("\(deps)/share/java")
        }
        if let resourcePath = Bundle.main.resourcePath {
            dirs.append("\(resourcePath)/java")
        }
        if let brewPrefix = environment["HOMEBREW_PREFIX"], !brewPrefix.isEmpty {
            let candidate = "\(brewPrefix)/share/java"
            if !dirs.contains(candidate) {
                dirs.append(candidate)
            }
        }
        for fallback in ["/opt/homebrew/share/java", "/usr/local/share/java"] where !dirs.contains(fallback) {
            dirs.append(fallback)
        }
        return dirs
    }

    /// Scans `searchDirectories` for a co-located pair of `libbluray-j2se-*.jar` and
    /// `libbluray-awt-j2se-*.jar` in the **same directory** (never mixing JARs across directories).
    public func discoverJars() -> BDJJarStatus {
        let fm = FileManager.default
        var firstPartial: BDJJarStatus?

        for rawDir in searchDirectories {
            let dir = rawDir.hasSuffix("/") && rawDir.count > 1 ? String(rawDir.dropLast()) : rawDir
            guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }

            let j2seMatches = entries
                .filter { $0.hasPrefix("libbluray-j2se-") && $0.hasSuffix(".jar") }
                .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            let awtMatches = entries
                .filter { $0.hasPrefix("libbluray-awt-j2se-") && $0.hasSuffix(".jar") }
                .sorted { $0.localizedStandardCompare($1) == .orderedDescending }

            if !j2seMatches.isEmpty && !awtMatches.isEmpty {
                // Prefer matching version pair when multiple versions exist in the same directory.
                for j2se in j2seMatches {
                    let suffix = String(j2se.dropFirst("libbluray-j2se-".count))
                    let expectedAWT = "libbluray-awt-j2se-\(suffix)"
                    if awtMatches.contains(expectedAWT) {
                        return BDJJarStatus(
                            j2seJarPath: "\(dir)/\(j2se)",
                            awtJarPath: "\(dir)/\(expectedAWT)"
                        )
                    }
                }
                return BDJJarStatus(
                    j2seJarPath: "\(dir)/\(j2seMatches[0])",
                    awtJarPath: "\(dir)/\(awtMatches[0])"
                )
            }

            if firstPartial == nil, (!j2seMatches.isEmpty || !awtMatches.isEmpty) {
                firstPartial = BDJJarStatus(
                    j2seJarPath: j2seMatches.first.map { "\(dir)/\($0)" },
                    awtJarPath: awtMatches.first.map { "\(dir)/\($0)" }
                )
            }
        }
        return firstPartial ?? BDJJarStatus(j2seJarPath: nil, awtJarPath: nil)
    }

    /// Evaluates whether both required BD-J JARs are available in the same directory on disk.
    public func evaluateJarReadiness() -> DiagnosticItem {
        let status = discoverJars()
        if status.isComplete {
            return DiagnosticItem(
                id: "bdj-jars",
                title: "libbluray BD-J JARs (Phase 4)",
                severity: .ok,
                summary: "检测到 libbluray-j2se 与 libbluray-awt-j2se JAR",
                detail: status.libblurayCPPath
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

    /// Applies single-path `LIBBLURAY_CP` and optional `JAVA_HOME` to the current process before `bd://menu`.
    /// Restricted to `@MainActor` because POSIX `setenv` is not thread-safe; skips redundant mutations.
    @MainActor
    public func applyToProcess() {
        if let cp = discoverJars().libblurayCPPath {
            ProcessEnvironmentStore.shared.apply(key: "LIBBLURAY_CP", value: cp)
        }
        if let customJavaHome, !customJavaHome.isEmpty {
            ProcessEnvironmentStore.shared.apply(key: "JAVA_HOME", value: customJavaHome)
        }
    }
}
