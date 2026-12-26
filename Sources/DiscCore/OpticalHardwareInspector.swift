import Foundation

/// Evaluates optical drive hardware caveats, macOS `DVD Player.app` auto-launch hazards,
/// and macOS 14/15+ TCC Removable Volumes read accessibility.
public enum OpticalHardwareInspector {
    /// Strict firmware-blocking RPC-2 drive mechanisms (notably Matshita/Panasonic) where
    /// `libdvdcss` statistical brute-force fallback is blocked in firmware on region mismatch.
    public static func isStrictRPC2Mechanism(vendor: String = "", model: String = "") -> Bool {
        let combined = "\(vendor) \(model)".uppercased()
        let markers = ["MATSHITA", "PANASONIC", "UJ260", "UJ262", "UJ272", "UJ-260", "UJ-272", "UJ8"]
        return markers.contains { combined.contains($0) }
    }

    /// Checks whether macOS `com.apple.digihub` is still set to auto-launch Apple's `DVD Player.app`
    /// on video DVD insertion (which can prompt and burn one of the drive's 5 hardware RPC-2 region changes).
    /// Returns `true` if auto-launch appears enabled (action == 100 or unset default), `false` if explicitly ignored (action == 1).
    public static func isSystemDVDPlayerAutoLaunchEnabled() -> Bool {
        guard let defaults = UserDefaults(suiteName: "com.apple.digihub"),
              let dvdDict = defaults.dictionary(forKey: "com.apple.digihub.dvd.video.appeared"),
              let action = dvdDict["action"] as? Int else {
            // Unconfigured macOS defaults to launching DVD Player.app on video DVD insertion.
            return true
        }
        // action == 1 means "Ignore" in macOS CDs & DVDs preferences.
        return action != 1
    }

    /// Probes whether the app currently has TCC Removable Volumes permission to read mounted optical volumes.
    public static func probeRemovableVolumesAccess(drives: [OpticalDrive]) -> DiagnosticItem {
        let mounted = drives.compactMap(\.mountPath)
        guard let firstMount = mounted.first else {
            return DiagnosticItem(
                id: "tcc-removable",
                title: "macOS 移动卷权限 (TCC Removable Volumes)",
                severity: .info,
                summary: "当前未挂载光盘，插盘后系统会弹出访问授权提示",
                detail: "Info.plist 已包含 NSRemovableVolumesUsageDescription。若插盘后提示无法读取，请到「系统设置 → 隐私与安全性 → 文件与文件夹」勾选移动宗卷。"
            )
        }

        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: firstMount)
            return DiagnosticItem(
                id: "tcc-removable",
                title: "macOS 移动卷权限 (TCC Removable Volumes)",
                severity: .ok,
                summary: "已正常读取光盘挂载卷 \(firstMount)"
            )
        } catch {
            return DiagnosticItem(
                id: "tcc-removable",
                title: "macOS 移动卷权限 (TCC Removable Volumes)",
                severity: .error,
                summary: "无法读取光盘挂载卷 \(firstMount)：\(error.localizedDescription)",
                detail: "请前往「系统设置 → 隐私与安全性 → 文件与文件夹」，为 MacBluRayPlayer 开启「可移动宗卷」权限后重启应用。"
            )
        }
    }

    /// Probes the active Java runtime by resolving `JAVA_HOME` (or `/usr/libexec/java_home`),
    /// parsing its major version, and verifying its real `libjvm.dylib` / `java` binary Mach-O architectures.
    public static func probeJavaRuntime(
        timeoutSeconds: TimeInterval = 4.0,
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) async -> JavaRuntimeInfo? {
        let fm = FileManager.default
        var resolvedHome: String?

        if let envHome = environment["JAVA_HOME"], !envHome.isEmpty {
            let trimmed = envHome.hasSuffix("/") && envHome.count > 1 ? String(envHome.dropLast()) : envHome
            if fm.isExecutableFile(atPath: "\(trimmed)/bin/java") {
                resolvedHome = trimmed
            }
        }

        if resolvedHome == nil && fm.isExecutableFile(atPath: "/usr/libexec/java_home") {
            let homeResult = await ProcessRunner.runCapture(
                executable: "/usr/libexec/java_home",
                arguments: [],
                timeoutSeconds: min(timeoutSeconds, 2.0),
                mergeStderr: false
            )
            if homeResult.launchError == nil, !homeResult.timedOut, homeResult.exitCode == 0 {
                let candidate = homeResult.outputString.trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty, fm.isExecutableFile(atPath: "\(candidate)/bin/java") {
                    resolvedHome = candidate
                }
            }
        }

        let javaExecutable = resolvedHome.map { "\($0)/bin/java" } ?? "/usr/bin/java"
        guard fm.isExecutableFile(atPath: javaExecutable) else {
            return nil
        }

        let result = await ProcessRunner.runCapture(
            executable: javaExecutable,
            arguments: ["-version"],
            timeoutSeconds: timeoutSeconds
        )
        guard result.launchError == nil, !result.timedOut, result.exitCode == 0 else {
            return nil
        }
        guard let major = EnvironmentDoctor.parseJavaMajorVersion(from: result.outputString) else {
            return nil
        }

        // Prefer inspecting the actual in-process `libjvm.dylib` that `libbluray` dlopens;
        // fall back to the resolved `java` binary.
        let archTargetPath: String
        if let home = resolvedHome {
            let serverJVM = "\(home)/lib/server/libjvm.dylib"
            let jreJVM = "\(home)/jre/lib/server/libjvm.dylib"
            if fm.fileExists(atPath: serverJVM) {
                archTargetPath = serverJVM
            } else if fm.fileExists(atPath: jreJVM) {
                archTargetPath = jreJVM
            } else {
                archTargetPath = javaExecutable
            }
        } else {
            archTargetPath = javaExecutable
        }

        let archs = MachOInspector.architectures(atPath: archTargetPath)
        return JavaRuntimeInfo(
            majorVersion: major,
            executablePath: javaExecutable,
            architectures: archs
        )
    }

    /// Detects the active Java major version via `probeJavaRuntime()` (deadlock-free).
    public static func probeJavaMajorVersion(timeoutSeconds: TimeInterval = 4.0) async -> Int? {
        await probeJavaRuntime(timeoutSeconds: timeoutSeconds)?.majorVersion
    }
}

/// Discovered Java runtime version and Mach-O architecture metadata for BD-J readiness.
public struct JavaRuntimeInfo: Sendable, Codable, Equatable {
    public let majorVersion: Int
    public let executablePath: String
    public let architectures: Set<MachOArchitecture>

    public init(
        majorVersion: Int,
        executablePath: String,
        architectures: Set<MachOArchitecture>
    ) {
        self.majorVersion = majorVersion
        self.executablePath = executablePath
        self.architectures = architectures
    }

    /// True when the resolved JDK binary (`libjvm.dylib` / `java`) contains an Apple Silicon `arm64` slice.
    public var isArm64: Bool {
        architectures.contains(.arm64)
    }
}
