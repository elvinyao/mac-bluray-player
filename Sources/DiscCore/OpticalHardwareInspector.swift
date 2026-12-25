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

    /// Detects the active Java major version via `java -version` with a short timeout (non-blocking).
    public static func probeJavaMajorVersion(timeoutSeconds: TimeInterval = 4.0) async -> Int? {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/java")
            process.arguments = ["-version"]

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            let semaphore = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in semaphore.signal() }

            do {
                try process.run()
            } catch {
                return nil
            }

            if semaphore.wait(timeout: .now() + timeoutSeconds) == .timedOut && process.isRunning {
                process.terminate()
                return nil
            }

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            return EnvironmentDoctor.parseJavaMajorVersion(from: output)
        }.value
    }
}
