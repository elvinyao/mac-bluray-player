import CLibBluray
import CLibMPV
import Foundation

/// Readiness badge for one of the four headline disc scenarios in Environment Doctor.
public struct CapabilityReadiness: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let severity: DiagnosticSeverity
    public let statusText: String

    public init(id: String, title: String, severity: DiagnosticSeverity, statusText: String) {
        self.id = id
        self.title = title
        self.severity = severity
        self.statusText = statusText
    }
}

/// Complete structured report produced by `EnvironmentDoctor.runFullDiagnostics`.
public struct EnvironmentDiagnosticReport: Sendable, Codable, Equatable {
    public let generatedAt: Date
    public let capabilities: [CapabilityReadiness]
    public let items: [DiagnosticItem]
    public let keyDBStatus: KeyDBStatus
    public let makeMKVProbe: MakeMKVProbeReport?

    public init(
        generatedAt: Date = Date(),
        capabilities: [CapabilityReadiness],
        items: [DiagnosticItem],
        keyDBStatus: KeyDBStatus,
        makeMKVProbe: MakeMKVProbeReport? = nil
    ) {
        self.generatedAt = generatedAt
        self.capabilities = capabilities
        self.items = items
        self.keyDBStatus = keyDBStatus
        self.makeMKVProbe = makeMKVProbe
    }
}

/// Evaluates local Apple Silicon playback, decryption (`arm64` Mach-O, `libaacs >= 0.12.0`,
/// `KEYDB.cfg`, MakeMKV `libmmbd_new` & LibreDrive), DVD RPC-2, TCC, and BD-J Java readiness.
public struct EnvironmentDoctor: Sendable {
    public static let minimumSafeLibAACSVersion = SemanticVersion(major: 0, minor: 12, patch: 0)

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

    /// Resolves candidate Homebrew installation prefixes in priority order (`HOMEBREW_PREFIX`, `/opt/homebrew`, `/usr/local`).
    public static func homebrewSearchPrefixes(
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) -> [String] {
        var prefixes: [String] = []
        if let envPrefix = environment["HOMEBREW_PREFIX"], !envPrefix.isEmpty {
            let trimmed = envPrefix.hasSuffix("/") && envPrefix.count > 1 ? String(envPrefix.dropLast()) : envPrefix
            prefixes.append(trimmed)
        }
        for fallback in ["/opt/homebrew", "/usr/local"] where !prefixes.contains(fallback) {
            prefixes.append(fallback)
        }
        return prefixes
    }

    /// Resolves an existing relative path under Homebrew (e.g. `lib/libaacs.dylib`, `bin/mkvmerge`).
    public static func resolveHomebrewPath(
        relativePath: String,
        requireExecutable: Bool = false,
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) -> String? {
        let fm = FileManager.default
        let trimmed = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
        for prefix in homebrewSearchPrefixes(environment: environment) {
            let candidate = "\(prefix)/\(trimmed)"
            if requireExecutable ? fm.isExecutableFile(atPath: candidate) : fm.fileExists(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Evaluates whether a JDK major version (and optional Mach-O architectures) is compatible with
    /// `libbluray` BD-J menus. Enforces Apple Silicon `arm64` JDK 11–23 (rejects Java 8 and Java 24+).
    public static func evaluateBDJJavaVersion(
        _ majorVersion: Int?,
        architectures: Set<MachOArchitecture>? = nil
    ) -> DiagnosticItem {
        guard let major = majorVersion else {
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .info,
                summary: "未检测到 JDK（可选，仅 BD-J 蓝光交互菜单需要）",
                detail: "如需体验日版 BD-J 菜单，请安装 Apple Silicon arm64 版 JDK 11 或 JDK 17 LTS；默认标题模式无需 Java。"
            )
        }
        if let archs = architectures, !archs.contains(.arm64) {
            let detected = archs.isEmpty
                ? "无法解析有效 Mach-O 头部"
                : archs.map(\.rawValue).sorted().joined(separator: ", ")
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .error,
                summary: "检测到 Java \(major)，但缺少 Apple Silicon arm64 架构（\(detected)）",
                detail: "libbluray 通过进程内 dlopen 加载 libjvm.dylib，必须使用 Apple Silicon arm64 版 JDK 11 或 JDK 17 LTS。"
            )
        }
        if major >= 24 {
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .error,
                summary: "Java \(major) 不兼容 libbluray BD-J（Java 24+ 已移除 SecurityManager）",
                detail: "请改用 Apple Silicon arm64 版 JDK 11 或 JDK 17 LTS（如 Eclipse Temurin 17）。"
            )
        }
        if major >= 11 && major <= 23 {
            let recommended = (major == 11 || major == 17) ? "推荐 LTS" : "兼容"
            return DiagnosticItem(
                id: "bdj-java",
                title: "BD-J Java Runtime (Phase 4)",
                severity: .ok,
                summary: "检测到 arm64 Java \(major)（\(recommended)）",
                detail: "兼容 libbluray BD-J 运行时（需同时具备 libbluray BD-J JAR）。"
            )
        }
        return DiagnosticItem(
            id: "bdj-java",
            title: "BD-J Java Runtime (Phase 4)",
            severity: .warning,
            summary: "Java \(major) 版本过低（BD-J 需要 arm64 JDK 11–23）",
            detail: "请升级为 Apple Silicon arm64 版 JDK 11 或 JDK 17 LTS（Java 8 不受支持）。"
        )
    }

    /// Evaluates `libaacs` installed version against the MR !19 Darwin SCSI CDB fix (`>= 0.12.0`).
    /// Fails closed (`.error`) if `architectures` is empty (corrupt/unreadable/non-Mach-O) or lacks `.arm64`.
    public static func evaluateLibAACSVersion(_ version: SemanticVersion?, architectures: Set<MachOArchitecture>) -> DiagnosticItem {
        if !architectures.contains(.arm64) {
            let detailSummary = architectures.isEmpty
                ? "无法解析有效 Mach-O 头部（文件可能已损坏或无权读取）"
                : "仅包含 \(architectures.map(\.rawValue).sorted().joined(separator: ", "))，缺少 arm64"
            return DiagnosticItem(
                id: "libaacs",
                title: "开源 libaacs (AACS 1.x)",
                severity: .error,
                summary: "架构不匹配：\(detailSummary)",
                detail: "请在 Apple Silicon 原生终端执行 `brew install libaacs` 安装 arm64 版本。"
            )
        }

        if let version, version < minimumSafeLibAACSVersion {
            return DiagnosticItem(
                id: "libaacs",
                title: "开源 libaacs (AACS 1.x)",
                severity: .warning,
                summary: "检测到旧版 libaacs \(version)（存在 macOS 光驱 AACS MMC Failure bug）",
                detail: "请执行 `brew upgrade libaacs` 升级至 >= 0.12.0（修复了 Darwin 16-byte SCSI CDB 问题）。"
            )
        }

        let versionLabel = version.map { "v\($0)" } ?? "arm64"
        return DiagnosticItem(
            id: "libaacs",
            title: "开源 libaacs (AACS 1.x)",
            severity: .ok,
            summary: "已就绪（\(versionLabel)，含 arm64 slice）",
            detail: "可搭配 KEYDB.cfg 播放 AACS 1.x 蓝光；4K UHD 与带总线加密的新盘请使用 MakeMKV。"
        )
    }

    /// Evaluates `KEYDB.cfg` readiness, taking into account whether MakeMKV (`libmmbd_new`) is active.
    /// When MakeMKV is installed and authorized, `KEYDB.cfg` is unnecessary (MakeMKV covers AACS 1.x/2.x,
    /// BD+, and 4K UHD), so this reports `.ok` (green) with an explanatory note.
    public static func evaluateKeyDBStatus(_ keyDB: KeyDBStatus, makeMKVReady: Bool) -> DiagnosticItem {
        if keyDB.exists {
            let dkPart = keyDB.deviceKeyCount > 0 ? " · DK: \(keyDB.deviceKeyCount)" : ""
            let detail = "路径：\(keyDB.fileURL?.path ?? "") · PK: \(keyDB.processingKeyCount) · HC: \(keyDB.hostCertificateCount)\(dkPart) · 碟片条目: \(keyDB.discEntryCount)"
            if !keyDB.hasUsableKeys {
                return DiagnosticItem(
                    id: "keydb",
                    title: "KEYDB.cfg (AACS 1.x 密钥库)",
                    severity: makeMKVReady ? .ok : .warning,
                    summary: makeMKVReady
                        ? "无需配置（已由 MakeMKV libmmbd_new 接管解密）"
                        : "文件存在但未解析到有效密钥条目",
                    detail: makeMKVReady
                        ? "当前已安装并启用 MakeMKV（完整支持最新 AACS 1.x/2.x、BD+ 与 4K UHD），无需依赖 KEYDB.cfg。\(detail)"
                        : detail
                )
            }
            if keyDB.isStale {
                return DiagnosticItem(
                    id: "keydb",
                    title: "KEYDB.cfg (AACS 1.x 密钥库)",
                    severity: makeMKVReady ? .ok : .warning,
                    summary: makeMKVReady
                        ? "已由 MakeMKV 接管（本地 KEYDB.cfg 超过 180 天，可忽略）"
                        : "已安装（超过 180 天未更新，部分新盘可能无密钥）",
                    detail: detail
                )
            }
            return DiagnosticItem(
                id: "keydb",
                title: "KEYDB.cfg (AACS 1.x 密钥库)",
                severity: .ok,
                summary: "已就绪（含 \(keyDB.discEntryCount) 条碟片密钥 / \(keyDB.processingKeyCount) 条 PK）",
                detail: detail
            )
        }

        if makeMKVReady {
            return DiagnosticItem(
                id: "keydb",
                title: "KEYDB.cfg (AACS 1.x 密钥库)",
                severity: .ok,
                summary: "无需配置（已安装 MakeMKV，由 libmmbd_new 自动接管解密）",
                detail: "已检测到 MakeMKV（支持最新 AACS 1.x/2.x、BD+ 与 4K UHD），完全不需要再配置 KEYDB.cfg；仅在改用开源 libaacs 后端时才需导入。"
            )
        }

        return DiagnosticItem(
            id: "keydb",
            title: "KEYDB.cfg (AACS 1.x 密钥库)",
            severity: .info,
            summary: "未检测到 KEYDB.cfg（若使用 MakeMKV 可忽略）",
            detail: "可点击上方「导入 KEYDB.cfg…」将自备密钥导入至 ~/Library/Preferences/aacs/KEYDB.cfg。"
        )
    }

    /// Evaluates BD-J capability readiness requiring BOTH a compatible arm64 JDK 11–23 AND co-located BD-J JARs.
    public static func evaluateBDJCapability(
        javaItem: DiagnosticItem,
        jarItem: DiagnosticItem
    ) -> CapabilityReadiness {
        if javaItem.severity == .ok && jarItem.severity == .ok {
            return CapabilityReadiness(
                id: "cap-bdj",
                title: "BD-J 菜单 (Phase 4)",
                severity: .ok,
                statusText: "JDK 与 BD-J JAR 就绪"
            )
        }
        if javaItem.severity == .error {
            return CapabilityReadiness(
                id: "cap-bdj",
                title: "BD-J 菜单 (Phase 4)",
                severity: .error,
                statusText: "JDK 不兼容"
            )
        }
        if javaItem.severity == .warning {
            return CapabilityReadiness(
                id: "cap-bdj",
                title: "BD-J 菜单 (Phase 4)",
                severity: .warning,
                statusText: "JDK 版本过低 (需 11–23)"
            )
        }
        if javaItem.severity == .ok {
            return CapabilityReadiness(
                id: "cap-bdj",
                title: "BD-J 菜单 (Phase 4)",
                severity: .info,
                statusText: "缺少 BD-J JAR (可选)"
            )
        }
        return CapabilityReadiness(
            id: "cap-bdj",
            title: "BD-J 菜单 (Phase 4)",
            severity: .info,
            statusText: "未装 JDK / JAR (可选)"
        )
    }

    /// Evaluates whether MakeMKV is actively healthy given baseline library check and optional deep probe.
    public static func isMakeMKVActiveReady(
        libraryOK: Bool,
        probe: MakeMKVProbeReport?
    ) -> Bool {
        guard libraryOK else { return false }
        if let probe {
            return probe.isHealthy
        }
        return true
    }

    /// Runs fast, synchronous baseline checks (no subprocess calls; ideal for startup and CI tests).
    public func runBaselineChecks(drives: [OpticalDrive] = []) -> [DiagnosticItem] {
        let keyDB = KeyDBInspector.inspectInstalled()
        return runBaselineChecks(drives: drives, keyDB: keyDB)
    }

    private func runBaselineChecks(drives: [OpticalDrive], keyDB: KeyDBStatus) -> [DiagnosticItem] {
        let fm = FileManager.default
        var items: [DiagnosticItem] = []

        #if arch(arm64)
        items.append(
            DiagnosticItem(
                id: "arch",
                title: "Apple Silicon 架构",
                severity: .ok,
                summary: "原生运行于 arm64"
            )
        )
        #else
        items.append(
            DiagnosticItem(
                id: "arch",
                title: "Apple Silicon 架构",
                severity: .warning,
                summary: "当前非 arm64（检测到 x86_64 / Rosetta）",
                detail: "请使用原生 arm64 Homebrew 与 arm64 MakeMKV 动态库。"
            )
        )
        #endif

        items.append(
            DiagnosticItem(
                id: "libmpv",
                title: "libmpv 播放引擎",
                severity: .ok,
                summary: "已链接 libmpv client API \(Self.linkedLibMPVAPIVersion())"
            )
        )

        items.append(
            DiagnosticItem(
                id: "libbluray",
                title: "libbluray 蓝光库",
                severity: .ok,
                summary: "已链接 libbluray \(Self.linkedLibBlurayVersion())"
            )
        )

        // MakeMKV libmmbd_new.dylib + Mach-O arm64 check (fail-closed on empty/corrupt header)
        let makeMKVPath = DecryptionBridge.defaultMakeMKVLibrary
        if fm.fileExists(atPath: makeMKVPath) {
            let archs = MachOInspector.architectures(atPath: makeMKVPath)
            if archs.contains(.arm64) {
                items.append(
                    DiagnosticItem(
                        id: "makemkv",
                        title: "MakeMKV (libmmbd_new)",
                        severity: .ok,
                        summary: "检测到 /Applications/MakeMKV.app 内的 libmmbd_new.dylib（含 arm64）",
                        detail: "将通过 LIBAACS_PATH（无 .dylib 后缀）自动桥接，支持最新日版 BD 与 4K UHD。"
                    )
                )
            } else {
                let archSummary = archs.isEmpty
                    ? "无法解析有效 Mach-O 头部（文件损坏或无权读取）"
                    : "缺少 arm64 架构（当前：\(archs.map(\.rawValue).sorted().joined(separator: ", "))）"
                items.append(
                    DiagnosticItem(
                        id: "makemkv",
                        title: "MakeMKV (libmmbd_new)",
                        severity: .error,
                        summary: "libmmbd_new.dylib \(archSummary)",
                        detail: "请下载最新版 Apple Silicon Universal MakeMKV 并安装至 /Applications/MakeMKV.app。"
                    )
                )
            }
        } else {
            items.append(
                DiagnosticItem(
                    id: "makemkv",
                    title: "MakeMKV (libmmbd_new)",
                    severity: .warning,
                    summary: "未安装（4K UHD 必需，日版商业蓝光强烈推荐）",
                    detail: "请将 MakeMKV.app 安装到 /Applications/ 根目录（不要移入子文件夹）。"
                )
            )
        }

        // Homebrew libaacs + version >= 0.12.0 + Mach-O arm64 check
        if let libaacsPath = Self.resolveHomebrewPath(relativePath: "lib/libaacs.dylib") {
            let archs = MachOInspector.architectures(atPath: libaacsPath)
            let version = MachOInspector.homebrewVersion(atPath: libaacsPath, formulaName: "libaacs")
            items.append(Self.evaluateLibAACSVersion(version, architectures: archs))
        } else {
            items.append(
                DiagnosticItem(
                    id: "libaacs",
                    title: "开源 libaacs (AACS 1.x)",
                    severity: .info,
                    summary: "未安装（如已使用 MakeMKV 则非必需）"
                )
            )
        }

        // KEYDB.cfg inspection (green/unneeded when arm64 MakeMKV libmmbd_new is installed)
        let makeMKVLibReady = items.first(where: { $0.id == "makemkv" })?.severity == .ok
        items.append(Self.evaluateKeyDBStatus(keyDB, makeMKVReady: makeMKVLibReady))

        // libdvdcss Mach-O arm64 check (fail-closed on empty/corrupt header)
        if let dvdcssPath = Self.resolveHomebrewPath(relativePath: "lib/libdvdcss.2.dylib") {
            let archs = MachOInspector.architectures(atPath: dvdcssPath)
            let arm64OK = archs.contains(.arm64)
            let failureSummary = archs.isEmpty
                ? "libdvdcss 无法解析有效 Mach-O 头部，请重装 Apple Silicon Homebrew 版本"
                : "libdvdcss 缺少 arm64 架构，请重装 Apple Silicon Homebrew 版本"
            items.append(
                DiagnosticItem(
                    id: "libdvdcss",
                    title: "libdvdcss (日版 2 区 DVD / CSS)",
                    severity: arm64OK ? .ok : .error,
                    summary: arm64OK
                        ? "已安装 \(dvdcssPath)（含 arm64）"
                        : failureSummary,
                    detail: "完整 dvd:// 播放还需通过 scripts/build-deps.sh 启用 libdvdnav。"
                )
            )
        } else {
            items.append(
                DiagnosticItem(
                    id: "libdvdcss",
                    title: "libdvdcss (日版 2 区 DVD / CSS)",
                    severity: .warning,
                    summary: "未安装 — 运行 `brew install libdvdcss` 以支持商业 DVD 解密"
                )
            )
        }

        // System DVD Player.app auto-launch check
        if OpticalHardwareInspector.isSystemDVDPlayerAutoLaunchEnabled() {
            items.append(
                DiagnosticItem(
                    id: "dvd-autolaunch",
                    title: "系统自带 DVD Player 自动启动检查",
                    severity: .warning,
                    summary: "macOS 默认会在插入 DVD 时自动弹出 DVD Player.app",
                    detail: "为避免播日版 2 区 DVD 时误触消耗光驱 5 次硬件区码机会，建议在「系统设置 → CD 与 DVD」将「插入视频 DVD 时」设为「忽略」。"
                )
            )
        } else {
            items.append(
                DiagnosticItem(
                    id: "dvd-autolaunch",
                    title: "系统自带 DVD Player 自动启动检查",
                    severity: .ok,
                    summary: "已设为忽略，不会干扰本应用或误耗硬件区码次数"
                )
            )
        }

        // Strict RPC-2 drive check on connected drives
        for drive in drives where OpticalHardwareInspector.isStrictRPC2Mechanism(vendor: drive.vendor, model: drive.model) {
            items.append(
                DiagnosticItem(
                    id: "rpc2-\(drive.bsdName)",
                    title: "严格硬件锁区机芯提醒 (\(drive.displayTitle))",
                    severity: .warning,
                    summary: "检测到 Matshita/Panasonic 机芯（严格 RPC-2 固件锁区）",
                    detail: "该机芯在固件层拒绝读取与当前区码不匹配的 DVD，libdvdcss 跨区暴力破解可能失效（蓝光不受影响）。"
                )
            )
        }

        // TCC Removable Volumes check
        items.append(OpticalHardwareInspector.probeRemovableVolumesAccess(drives: drives))

        return items
    }

    /// Runs full asynchronous diagnostics including watchdog-protected `makemkvcon -r info list`,
    /// BD-J Java version + arm64 architecture probe, and Phase 5 tool availability checks.
    public func runFullDiagnostics(
        drives: [OpticalDrive] = [],
        runMakeMKVProbe: Bool = true
    ) async -> EnvironmentDiagnosticReport {
        let keyDB = KeyDBInspector.inspectInstalled()
        var items = runBaselineChecks(drives: drives, keyDB: keyDB)

        async let javaRuntimeTask = OpticalHardwareInspector.probeJavaRuntime()
        let makeMKVReport: MakeMKVProbeReport? = runMakeMKVProbe
            ? await MakeMKVProbeRunner.run()
            : nil
        let javaRuntime = await javaRuntimeTask

        // Append MakeMKV deep probe results
        if let probe = makeMKVReport, probe.isInstalled {
            if let err = probe.errorSummary {
                items.append(
                    DiagnosticItem(
                        id: "makemkv-probe",
                        title: "MakeMKV 授权与光驱深度探测",
                        severity: probe.timedOut ? .warning : .error,
                        summary: err,
                        detail: probe.version.map { "检测版本：MakeMKV \($0)" }
                    )
                )
            } else {
                let ver = probe.version ?? "已就绪"
                let driveSummary = probe.drives.isEmpty
                    ? "MakeMKV \(ver) 授权正常（未检测到已连接光驱）"
                    : "MakeMKV \(ver) 授权正常 · 识别到 \(probe.drives.count) 台光驱"
                items.append(
                    DiagnosticItem(
                        id: "makemkv-probe",
                        title: "MakeMKV 授权与光驱深度探测",
                        severity: .ok,
                        summary: driveSummary
                    )
                )
            }

            for drv in probe.drives {
                let sev: DiagnosticSeverity = (drv.libreDriveStatus == .enabled) ? .ok : (drv.isStrictRPC2Mechanism ? .warning : .info)
                items.append(
                    DiagnosticItem(
                        id: "makemkv-drv-\(drv.driveIndex)",
                        title: "光驱硬件内芯：\(drv.driveName)",
                        severity: sev,
                        summary: "LibreDrive: \(drv.libreDriveStatus.rawValue)" + (drv.firmwareInfo.map { " · \($0)" } ?? ""),
                        detail: drv.uhdGuidance
                    )
                )
            }
        }

        // Re-evaluate KEYDB status with deep MakeMKV authorization result so expired/too-old/crashed/timed-out
        // MakeMKV never falsely marks KEYDB as covered.
        let makeMKVLibOK = items.first(where: { $0.id == "makemkv" })?.severity == .ok
        let makeMKVActiveOK = Self.isMakeMKVActiveReady(libraryOK: makeMKVLibOK, probe: makeMKVReport)
        if let keyDBIdx = items.firstIndex(where: { $0.id == "keydb" }) {
            items[keyDBIdx] = Self.evaluateKeyDBStatus(keyDB, makeMKVReady: makeMKVActiveOK)
        }

        // Append BD-J Java & JAR evaluation
        let javaItem = Self.evaluateBDJJavaVersion(
            javaRuntime?.majorVersion,
            architectures: javaRuntime?.architectures
        )
        let jarItem = BDJEnvironmentBridge().evaluateJarReadiness()
        items.append(javaItem)
        items.append(jarItem)

        // Phase 5 tool checks preview
        let fm = FileManager.default
        let hasMkvmerge = Self.resolveHomebrewPath(relativePath: "bin/mkvmerge", requireExecutable: true) != nil
        let hasNewfsUDF = fm.isExecutableFile(atPath: "/sbin/newfs_udf")
        let hasDrutil = fm.isExecutableFile(atPath: "/usr/bin/drutil")
        items.append(
            DiagnosticItem(
                id: "phase5-tools",
                title: "翻录与刻录工具链 (Phase 5 预检)",
                severity: (hasMkvmerge && hasNewfsUDF && hasDrutil) ? .ok : .info,
                summary: "mkvmerge: \(hasMkvmerge ? "✓" : "未装") · newfs_udf 2.50: \(hasNewfsUDF ? "✓" : "缺失") · drutil: \(hasDrutil ? "✓" : "缺失")",
                detail: hasMkvmerge ? nil : "运行 `brew install mkvtoolnix ffmpeg` 可提前补齐 Phase 5 无损翻录与转码工具。"
            )
        )

        let capabilities = buildCapabilities(
            items: items,
            keyDB: keyDB,
            makeMKVProbe: makeMKVReport,
            javaItem: javaItem,
            jarItem: jarItem
        )

        return EnvironmentDiagnosticReport(
            capabilities: capabilities,
            items: items,
            keyDBStatus: keyDB,
            makeMKVProbe: makeMKVReport
        )
    }

    private func buildCapabilities(
        items: [DiagnosticItem],
        keyDB: KeyDBStatus,
        makeMKVProbe: MakeMKVProbeReport?,
        javaItem: DiagnosticItem,
        jarItem: DiagnosticItem
    ) -> [CapabilityReadiness] {
        let makeMKVLibOK = items.first(where: { $0.id == "makemkv" })?.severity == .ok
        let makeMKVActiveOK = Self.isMakeMKVActiveReady(libraryOK: makeMKVLibOK, probe: makeMKVProbe)
        let libaacsOK = items.first(where: { $0.id == "libaacs" })?.severity == .ok
        let dvdcssOK = items.first(where: { $0.id == "libdvdcss" })?.severity == .ok

        let makeMKVUnhealthyReason: String? = {
            guard makeMKVLibOK, let probe = makeMKVProbe, !probe.isHealthy else { return nil }
            if probe.isEvaluationExpired {
                return "MakeMKV 授权 / Beta Key 已过期"
            }
            if probe.isVersionTooOld {
                return "MakeMKV 版本过旧，请更新"
            }
            if probe.timedOut {
                return "MakeMKV 探测超时，请重试"
            }
            return "MakeMKV 探测异常（见下方详情）"
        }()

        // 1. 1080p Commercial Blu-ray
        let bd1080: CapabilityReadiness
        if makeMKVActiveOK {
            bd1080 = CapabilityReadiness(id: "cap-bd", title: "1080p 商业蓝光", severity: .ok, statusText: "就绪 (MakeMKV)")
        } else if libaacsOK && keyDB.hasUsableKeys {
            bd1080 = CapabilityReadiness(id: "cap-bd", title: "1080p 商业蓝光", severity: .warning, statusText: "仅 AACS 1.x (KEYDB)")
        } else {
            bd1080 = CapabilityReadiness(
                id: "cap-bd",
                title: "1080p 商业蓝光",
                severity: .error,
                statusText: makeMKVUnhealthyReason ?? "需配置 MakeMKV 或 KEYDB"
            )
        }

        // 2. 4K UHD Blu-ray
        let uhd: CapabilityReadiness
        if makeMKVActiveOK {
            let anyEnabled = makeMKVProbe?.drives.contains(where: { $0.libreDriveStatus == .enabled }) ?? false
            let anyDisabledOnly = (makeMKVProbe?.drives.isEmpty == false) && (makeMKVProbe?.drives.allSatisfy { $0.libreDriveStatus == .disabled } ?? false)
            if anyEnabled {
                uhd = CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .ok, statusText: "LibreDrive 已就绪")
            } else if anyDisabledOnly {
                uhd = CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .error, statusText: "光驱不支持 LibreDrive")
            } else {
                uhd = CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .warning, statusText: "待插盘验证 LibreDrive")
            }
        } else {
            uhd = CapabilityReadiness(
                id: "cap-uhd",
                title: "4K UHD 蓝光",
                severity: .error,
                statusText: makeMKVUnhealthyReason ?? "需有效 MakeMKV + LibreDrive"
            )
        }

        // 3. Japanese Region 2 DVD
        let dvd = CapabilityReadiness(
            id: "cap-dvd",
            title: "日版 2 区 DVD",
            severity: dvdcssOK ? .ok : .warning,
            statusText: dvdcssOK ? "libdvdcss 就绪" : "需安装 libdvdcss"
        )

        // 4. BD-J Interactive Menus (requires BOTH compatible arm64 JDK 11–23 AND BD-J JARs)
        let bdj = Self.evaluateBDJCapability(javaItem: javaItem, jarItem: jarItem)

        return [bd1080, uhd, dvd, bdj]
    }
}
