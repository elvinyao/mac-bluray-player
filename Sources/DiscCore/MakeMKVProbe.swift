import Foundation

/// LibreDrive capability state parsed from `makemkvcon -r info list`.
public enum LibreDriveStatus: String, Sendable, Codable, Equatable {
    case enabled = "Enabled (UHD Ready)"
    case possible = "Possible (Firmware / SDF Required)"
    case disabled = "Disabled / Unsupported"
    case unknown = "Unknown"
}

/// Optical drive hardware record discovered by `makemkvcon -r info list` (pierces USB OEM enclosures).
public struct MakeMKVDriveReport: Sendable, Codable, Equatable, Identifiable {
    public let id: Int
    public let driveIndex: Int
    public let driveName: String
    public let discName: String
    public let devicePath: String
    public let libreDriveStatus: LibreDriveStatus
    public let drivePlatform: String?
    public let firmwareInfo: String?
    public let highestAACSVersion: Int?
    public let isStrictRPC2Mechanism: Bool
    public let uhdGuidance: String

    public init(
        driveIndex: Int,
        driveName: String,
        discName: String,
        devicePath: String,
        libreDriveStatus: LibreDriveStatus = .unknown,
        drivePlatform: String? = nil,
        firmwareInfo: String? = nil,
        highestAACSVersion: Int? = nil,
        isStrictRPC2Mechanism: Bool = false,
        uhdGuidance: String = ""
    ) {
        self.id = driveIndex
        self.driveIndex = driveIndex
        self.driveName = driveName
        self.discName = discName
        self.devicePath = devicePath
        self.libreDriveStatus = libreDriveStatus
        self.drivePlatform = drivePlatform
        self.firmwareInfo = firmwareInfo
        self.highestAACSVersion = highestAACSVersion
        self.isStrictRPC2Mechanism = isStrictRPC2Mechanism
        self.uhdGuidance = uhdGuidance
    }
}

/// Complete parsed result from running `makemkvcon -r --progress=-same info list`.
public struct MakeMKVProbeReport: Sendable, Codable, Equatable {
    public let isInstalled: Bool
    public let version: String?
    public let isEvaluationExpired: Bool
    public let isVersionTooOld: Bool
    public let timedOut: Bool
    public let busEncryptionWarning: Bool
    public let drives: [MakeMKVDriveReport]
    public let rawMessages: [String]
    public let errorSummary: String?

    public init(
        isInstalled: Bool,
        version: String? = nil,
        isEvaluationExpired: Bool = false,
        isVersionTooOld: Bool = false,
        timedOut: Bool = false,
        busEncryptionWarning: Bool = false,
        drives: [MakeMKVDriveReport] = [],
        rawMessages: [String] = [],
        errorSummary: String? = nil
    ) {
        self.isInstalled = isInstalled
        self.version = version
        self.isEvaluationExpired = isEvaluationExpired
        self.isVersionTooOld = isVersionTooOld
        self.timedOut = timedOut
        self.busEncryptionWarning = busEncryptionWarning
        self.drives = drives
        self.rawMessages = rawMessages
        self.errorSummary = errorSummary
    }

    /// True only when MakeMKV is installed, executed cleanly without timeout/error, and is authorized/up-to-date.
    public var isHealthy: Bool {
        isInstalled && errorSummary == nil && !timedOut && !isEvaluationExpired && !isVersionTooOld
    }
}

/// Pure robot-mode parser for `makemkvcon -r --cache=1 --progress=-same info disc:9999` output.
public enum MakeMKVRobotParser {
    public static func parse(
        output: String,
        timedOut: Bool = false,
        exitCode: Int32 = 0,
        terminatedBySignal: Bool = false
    ) -> MakeMKVProbeReport {
        var version: String?
        var isEvaluationExpired = false
        var isVersionTooOld = false
        var busEncryptionWarning = false
        var rawMessages: [String] = []
        var parsedDrives: [(index: Int, name: String, disc: String, device: String)] = []

        var detectedLibreDrive: LibreDriveStatus = .unknown
        var detectedPlatform: String?
        var detectedFirmware: String?
        var highestAACS: Int?
        var sawDummyDiscOpenFailure = false
        var sawDriveEnumeration = false

        output.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }

            if line.hasPrefix("MSG:") {
                let fields = parseCSVFields(String(line.dropFirst(4)))
                let code = fields.first.flatMap { Int($0) } ?? 0
                let message = fields.count >= 4 ? fields[3] : line
                rawMessages.append(message)
                if code == 5010 {
                    sawDummyDiscOpenFailure = true
                }

                let lower = message.lowercased()
                if version == nil, lower.contains("makemkv v") {
                    version = extractVersion(from: message)
                }
                if code == 5050 || code == 5051 || lower.contains("evaluation period has expired") || lower.contains("shareware functionality has expired") {
                    isEvaluationExpired = true
                }
                if code == 5021 || lower.contains("this application version is too old") {
                    isVersionTooOld = true
                }
                if lower.contains("bus encryption") {
                    busEncryptionWarning = true
                }
                if lower.contains("libredrive") || lower.contains("status: enabled") || lower.contains("status: possible") || lower.contains("status: disabled") {
                    if lower.contains("status: disabled") || lower.contains("not supported") || lower.contains("not enabled") {
                        detectedLibreDrive = .disabled
                    } else if lower.contains("status: possible") || (lower.contains("possible") && lower.contains("firmware")) {
                        detectedLibreDrive = .possible
                    } else if lower.contains("status: enabled") || (lower.contains("libredrive information") && lower.contains("enabled")) {
                        detectedLibreDrive = .enabled
                    }
                }
                if lower.contains("drive platform:") {
                    detectedPlatform = extractAfterColon(message)
                }
                if lower.contains("firmware type:") || lower.contains("firmware version:") {
                    detectedFirmware = extractAfterColon(message)
                }
                if lower.contains("highest aacs version:") {
                    if let val = extractAfterColon(message), let num = Int(val.filter(\.isNumber)) {
                        highestAACS = num
                    }
                }
            } else if line.hasPrefix("DRV:") {
                // Empty slots (`visible == 256`) still prove that drive enumeration ran.
                sawDriveEnumeration = true
                let fields = parseCSVFields(String(line.dropFirst(4)))
                // DRV:index,visible,enabled,flags,"driveName","discName","deviceName"
                guard fields.count >= 7,
                      let index = Int(fields[0]),
                      let visible = Int(fields[1]),
                      visible != 256 else {
                    return
                }
                let driveName = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
                let discName = fields[5].trimmingCharacters(in: .whitespacesAndNewlines)
                let devicePath = fields[6].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !driveName.isEmpty else { return }
                parsedDrives.append((index, driveName, discName, devicePath))
            }
        }

        // `makemkvcon -r info list` emits LibreDrive MSG lines without a drive index tag.
        // Only apply unscoped global LibreDrive metadata when a single optical drive is reported;
        // with multiple drives, avoid smearing one drive's status onto unrelated drives.
        let applyGlobalLibreDrive = (parsedDrives.count == 1)

        let drives = parsedDrives.map { entry -> MakeMKVDriveReport in
            let strictRPC2 = OpticalHardwareInspector.isStrictRPC2Mechanism(model: entry.name)
            let scopedReported = applyGlobalLibreDrive ? detectedLibreDrive : .unknown
            let effectiveLibreDrive = inferLibreDriveStatus(
                reported: scopedReported,
                driveName: entry.name
            )
            let guidance = uhdCompatibilityGuidance(
                driveName: entry.name,
                libreDrive: effectiveLibreDrive,
                isStrictRPC2: strictRPC2
            )
            return MakeMKVDriveReport(
                driveIndex: entry.index,
                driveName: entry.name,
                discName: entry.disc,
                devicePath: entry.device,
                libreDriveStatus: effectiveLibreDrive,
                drivePlatform: applyGlobalLibreDrive ? detectedPlatform : nil,
                firmwareInfo: applyGlobalLibreDrive ? detectedFirmware : nil,
                highestAACSVersion: applyGlobalLibreDrive ? highestAACS : nil,
                isStrictRPC2Mechanism: strictRPC2,
                uhdGuidance: guidance
            )
        }

        let isSignalCrash = terminatedBySignal || exitCode < 0 || (exitCode >= 129 && exitCode <= 192)
        // `info disc:9999` intentionally targets a nonexistent disc, so makemkvcon commonly exits non-zero
        // (e.g. 1 / 10 / 255) after a successful probe. The startup banner alone does not prove success:
        // also require evidence that the probe got as far as enumerating drives (`DRV:`) or failing to
        // open the dummy disc (`MSG:5010`). Any other non-zero exit is a real failure.
        let reachedDummyDiscProbe = (version != nil) && (sawDummyDiscOpenFailure || sawDriveEnumeration)

        var errorSummary: String?
        if timedOut {
            errorSummary = "makemkvcon 探测超时（部分 USB 光驱盒在 SDF auto 阶段可能挂起），建议断开重连光驱或更新 MakeMKV。"
        } else if isEvaluationExpired {
            errorSummary = "MakeMKV Beta Key / 试用期已过期，libmmbd_new 会静默失效。请在 MakeMKV 中更新最新 Beta Key 或输入永久授权。"
        } else if isVersionTooOld {
            errorSummary = "MakeMKV 版本过旧，请前往 makemkv.com 更新至最新版本。"
        } else if isSignalCrash {
            errorSummary = "makemkvcon 异常崩溃（exit code \(exitCode)），请检查 MakeMKV 安装完整性或重新安装 MakeMKV。"
        } else if exitCode != 0 && !reachedDummyDiscProbe {
            errorSummary = "makemkvcon 异常退出（exit code \(exitCode)），请检查 MakeMKV 安装完整性或系统权限。"
        }

        return MakeMKVProbeReport(
            isInstalled: true,
            version: version,
            isEvaluationExpired: isEvaluationExpired,
            isVersionTooOld: isVersionTooOld,
            timedOut: timedOut,
            busEncryptionWarning: busEncryptionWarning,
            drives: drives,
            rawMessages: rawMessages,
            errorSummary: errorSummary
        )
    }

    private static func inferLibreDriveStatus(reported: LibreDriveStatus, driveName: String) -> LibreDriveStatus {
        if reported != .unknown {
            return reported
        }
        let upper = driveName.uppercased()
        if upper.contains("MATSHITA") || upper.contains("PANASONIC") || upper.contains("UJ2") {
            return .disabled
        }
        return .unknown
    }

    /// Generates practical Japanese-market optical drive UHD / LibreDrive guidance.
    public static func uhdCompatibilityGuidance(
        driveName: String,
        libreDrive: LibreDriveStatus,
        isStrictRPC2: Bool
    ) -> String {
        let upper = driveName.uppercased()
        var notes: [String] = []

        switch libreDrive {
        case .enabled:
            notes.append("LibreDrive 已激活，可支持 4K UHD（需原生 UHD 机型或已刷 UHD 固件）及最新 AACS 蓝光。")
        case .possible:
            if upper.contains("HL-DT-ST") || upper.contains("BU40N") || upper.contains("BP60") || upper.contains("BP50") {
                notes.append("检测到 LG/HL-DT-ST 机芯（日系 Buffalo/Logitec/I-O DATA 常见贴牌）：普通 1080p BD/DVD 可直接播；4K UHD 通常需要刷入 LibreDrive 兼容固件。")
            } else if upper.contains("PIONEER") {
                notes.append("检测到 Pioneer 机芯：2025-11 后的 MakeMKV SDF 已原生解锁多数原生 UHD 机型（如 BDR-XD08U/X13U），非 UHD 机型需跨刷或仅播 1080p BD/DVD。")
            } else {
                notes.append("光驱支持 LibreDrive，插入光盘后由 MakeMKV 自动激活或按机型核对固件。")
            }
        case .disabled:
            notes.append("当前机芯不支持 4K UHD LibreDrive，但仍可正常播放 1080p 商业蓝光（配合 MakeMKV）和 DVD。")
        case .unknown:
            if upper.contains("PIONEER") {
                notes.append("检测到 Pioneer 机芯：插入一张蓝光盘后再次探测可读取实时 LibreDrive 与固件状态。")
            } else if upper.contains("HL-DT-ST") {
                notes.append("检测到 LG/HL-DT-ST 机芯：插入光盘后可读取实时 LibreDrive 状态（4K UHD 取决于固件版本）。")
            } else {
                notes.append("插入蓝光盘后重新探测可获取该光驱的实时 LibreDrive 状态。")
            }
        }

        if isStrictRPC2 {
            notes.append("注意：Matshita/Panasonic 机芯属于严格硬件锁区（RPC-2），若播放非当前区码的日版 2 区 DVD，libdvdcss 暴力破解可能会被固件拦截。")
        }

        return notes.joined(separator: " ")
    }

    private static func extractVersion(from message: String) -> String? {
        guard let range = message.range(of: #"v\d+\.\d+(\.\d+)?"#, options: .regularExpression) else {
            return nil
        }
        return String(message[range])
    }

    private static func extractAfterColon(_ message: String) -> String? {
        guard let idx = message.firstIndex(of: ":") else { return nil }
        let after = message[message.index(after: idx)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return after.isEmpty ? nil : after
    }

    /// Parses comma-separated MakeMKV robot fields respecting double quotes and backslash escapes (`\"`, `\\`).
    public static func parseCSVFields(_ input: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        var iterator = input.makeIterator()

        while let ch = iterator.next() {
            if inQuotes && ch == "\\" {
                if let escaped = iterator.next() {
                    switch escaped {
                    case "\"", "\\":
                        current.append(escaped)
                    case "n":
                        current.append("\n")
                    case "r":
                        current.append("\r")
                    case "t":
                        current.append("\t")
                    default:
                        current.append("\\")
                        current.append(escaped)
                    }
                } else {
                    current.append("\\")
                }
            } else if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "," && !inQuotes {
                fields.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        fields.append(current)
        return fields
    }
}

/// Runs `/Applications/MakeMKV.app/Contents/MacOS/makemkvcon -r --cache=1 --progress=-same info disc:9999`
/// with a strict watchdog timeout and concurrent pipe draining (prevents 64 KB pipe buffer deadlocks).
public enum MakeMKVProbeRunner {
    public static let defaultExecutable = "/Applications/MakeMKV.app/Contents/MacOS/makemkvcon"
    public static let probeArguments = ["-r", "--cache=1", "--progress=-same", "info", "disc:9999"]

    public static func run(
        executablePath: String = defaultExecutable,
        timeoutSeconds: TimeInterval = 12.0
    ) async -> MakeMKVProbeReport {
        guard FileManager.default.isExecutableFile(atPath: executablePath) else {
            return MakeMKVProbeReport(
                isInstalled: false,
                errorSummary: "未在 /Applications/MakeMKV.app 检测到 MakeMKV（4K UHD 必需，日版商业蓝光强烈推荐）。"
            )
        }

        let result = await ProcessRunner.runCapture(
            executable: executablePath,
            arguments: probeArguments,
            timeoutSeconds: timeoutSeconds
        )
        if let launchError = result.launchError {
            return MakeMKVProbeReport(
                isInstalled: true,
                errorSummary: "无法启动 makemkvcon：\(launchError)"
            )
        }
        return MakeMKVRobotParser.parse(
            output: result.outputString,
            timedOut: result.timedOut,
            exitCode: result.exitCode,
            terminatedBySignal: result.terminatedBySignal
        )
    }
}
