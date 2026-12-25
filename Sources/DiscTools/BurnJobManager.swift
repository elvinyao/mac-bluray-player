import Combine
import DiscCore
import Foundation

/// Mastering mode for Phase 5 optical disc burning (never uses `xorriso` for UDF).
public enum BurnSourceKind: String, Sendable, Codable, Equatable, CaseIterable {
    case bdmvUDF250 = "蓝光 BDMV / 数据盘 (UDF 2.50)"
    case dvdVideoUDF102 = "DVD-Video (VIDEO_TS · UDF 1.02 + ISO)"
    case existingISO = "已有 .iso 镜像直刻"
}

/// Disc erase mode for rewritable BD-RE / DVD-RW media.
public enum DiscEraseMode: String, Sendable, Codable, Equatable, CaseIterable {
    case quick = "快速擦除 (Quick)"
    case full = "完全擦除 (Full)"

    public var drutilFlag: String {
        switch self {
        case .quick: return "quick"
        case .full: return "full"
        }
    }
}

/// Parsed optical media summary returned by `drutil status -xml`.
public struct DRUtilMediaStatus: Sendable, Codable, Equatable {
    public let driveName: String
    public let mediaType: String
    public let isBlank: Bool
    public let isErasable: Bool
    public let freeSpaceMB: Int?

    public init(
        driveName: String,
        mediaType: String,
        isBlank: Bool,
        isErasable: Bool,
        freeSpaceMB: Int? = nil
    ) {
        self.driveName = driveName
        self.mediaType = mediaType
        self.isBlank = isBlank
        self.isErasable = isErasable
        self.freeSpaceMB = freeSpaceMB
    }
}

/// Pure `drutil` command argument builder.
public enum DRUtilCommandBuilder {
    public static let defaultExecutable = "/usr/bin/drutil"

    public static func statusXMLArguments() -> [String] {
        ["status", "-xml"]
    }

    public static func burnArguments(
        imagePath: String,
        speed: Int? = nil,
        verify: Bool = true
    ) -> [String] {
        var args = ["burn"]
        if verify {
            args.append("-verify")
        } else {
            args.append("-noverify")
        }
        if let speed, speed > 0 {
            args += ["-speed", "\(speed)"]
        }
        args.append(imagePath)
        return args
    }

    public static func eraseArguments(mode: DiscEraseMode) -> [String] {
        ["erase", mode.drutilFlag]
    }
}

/// Pure plist XML parser for `drutil status -xml`.
public enum DRUtilXMLParser {
    public static func parseStatus(plistData: Data) -> DRUtilMediaStatus? {
        guard let obj = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
              let dict = obj as? [String: Any] else {
            return nil
        }

        let vendor = (dict["vendor"] as? String) ?? ""
        let product = (dict["product"] as? String) ?? ""
        let driveName = [vendor, product].filter { !$0.isEmpty }.joined(separator: " ")

        let statusDict = (dict["status"] as? [String: Any]) ?? dict
        let mediaInfo = (statusDict["DRDeviceMediaInfoKey"] as? [String: Any]) ?? statusDict
        let mediaType = (mediaInfo["DRDeviceMediaTypeKey"] as? String) ?? "Unknown"
        let isBlank = (mediaInfo["DRDeviceMediaIsBlankKey"] as? Bool) ?? false
        let isErasable = (mediaInfo["DRDeviceMediaIsErasableKey"] as? Bool) ?? false

        var freeSpaceMB: Int?
        if let blocks = mediaInfo["DRDeviceMediaFreeSpaceKey"] as? Int {
            // Optical blocks are 2048 bytes -> divide by 512 for MB.
            freeSpaceMB = blocks / 512
        }

        return DRUtilMediaStatus(
            driveName: driveName.isEmpty ? "Optical Drive" : driveName,
            mediaType: mediaType,
            isBlank: isBlank,
            isErasable: isErasable,
            freeSpaceMB: freeSpaceMB
        )
    }
}

/// Manages Phase 5 two-stage Master -> Burn workflows (`newfs_udf -r 2.50` / `hdiutil makehybrid`
/// + `drutil burn -verify` / `drutil erase`) under exclusive `DriveSessionCoordinator` leases.
@MainActor
public final class BurnJobManager: ObservableObject {
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var statusMessage: String = "就绪"
    @Published public private(set) var logLines: [String] = []
    @Published public private(set) var mediaStatus: DRUtilMediaStatus?
    @Published public private(set) var lastError: String?

    private var activeProcess: Process?

    public init() {}

    public func cancelCurrentJob() {
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
            appendLog("已发送终止信号。")
        }
    }

    /// Queries writable blank/erasable media status via `drutil status -xml`.
    public func refreshMediaStatus() async {
        let result = await runCaptureProcess(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: DRUtilCommandBuilder.statusXMLArguments()
        )
        if result.exitCode == 0, let parsed = DRUtilXMLParser.parseStatus(plistData: result.outputData) {
            mediaStatus = parsed
        }
    }

    /// Executes the verified two-stage Master -> Burn workflow.
    public func runBurn(
        sourceURL: URL,
        sourceKind: BurnSourceKind,
        volumeName: String,
        speed: Int?,
        verify: Bool,
        driveID: String?,
        coordinator: DriveSessionCoordinator
    ) async {
        guard !isRunning else { return }
        lastError = nil
        logLines = ["==> 开始刻录流程 (\(sourceKind.rawValue))"]

        var lease: DriveLease?
        if let driveID {
            do {
                lease = try await coordinator.acquire(driveID: driveID, role: .burning)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }

        isRunning = true
        defer {
            isRunning = false
            let leaseToRelease = lease
            Task {
                if let leaseToRelease {
                    await coordinator.release(leaseToRelease)
                }
            }
        }

        let tempWorkDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-bluray-burn-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempWorkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorkDir) }

        let imageToBurn: URL
        switch sourceKind {
        case .existingISO:
            imageToBurn = sourceURL
        case .dvdVideoUDF102:
            statusMessage = "Stage 1: 生成 DVD-Video (UDF 1.02 + ISO) 镜像…"
            let outISO = tempWorkDir.appendingPathComponent("dvd_master.iso")
            let args = UDFMasteringSpec.dvdVideoHybridArguments(
                sourceDirectory: sourceURL.path,
                outputISOPath: outISO.path,
                volumeName: sanitizedVolumeName(volumeName)
            )
            let code = await runStreamingProcess(executable: "/usr/bin/hdiutil", arguments: args)
            guard code == 0 else {
                lastError = "DVD-Video 镜像制作失败 (hdiutil exit \(code))"
                return
            }
            imageToBurn = outISO
        case .bdmvUDF250:
            statusMessage = "Stage 1: 使用 /sbin/newfs_udf -r 2.50 制作蓝光镜像…"
            guard let mastered = await masterBluRayUDF250Image(
                sourceDirectory: sourceURL,
                volumeName: sanitizedVolumeName(volumeName),
                workDir: tempWorkDir
            ) else {
                return
            }
            imageToBurn = mastered
        }

        statusMessage = "Stage 2: 正在通过 drutil 物理刻录并校验…"
        let burnArgs = DRUtilCommandBuilder.burnArguments(
            imagePath: imageToBurn.path,
            speed: speed,
            verify: verify
        )
        let burnCode = await runStreamingProcess(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: burnArgs
        )
        if burnCode == 0 {
            statusMessage = "刻录并校验完成！"
            appendLog("✓ 物理刻录成功完成。")
        } else {
            lastError = "drutil 刻录失败 (exit \(burnCode))，请检查空白光盘状态与日志。"
            statusMessage = "刻录失败"
        }
    }

    /// Erases a rewritable BD-RE / DVD-RW disc. Must ONLY be invoked after explicit user confirmation.
    public func runErase(
        mode: DiscEraseMode,
        driveID: String?,
        coordinator: DriveSessionCoordinator
    ) async {
        guard !isRunning else { return }
        lastError = nil
        logLines = ["==> 开始擦除光盘 (\(mode.rawValue))"]

        var lease: DriveLease?
        if let driveID {
            do {
                lease = try await coordinator.acquire(driveID: driveID, role: .burning)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }

        isRunning = true
        statusMessage = "正在擦除可擦写光盘…"
        let code = await runStreamingProcess(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: DRUtilCommandBuilder.eraseArguments(mode: mode)
        )
        if let lease {
            await coordinator.release(lease)
        }
        isRunning = false

        if code == 0 {
            statusMessage = "光盘擦除完成"
            appendLog("✓ 擦除完成。")
        } else {
            lastError = "擦除失败 (drutil exit \(code))"
            statusMessage = "擦除失败"
        }
    }

    /// Stage 1A: Creates a blank raw image, formats with `/sbin/newfs_udf -r 2.50 --dup-meta-part-file`,
    /// copies source contents with `COPYFILE_DISABLE=1`, strips macOS metadata, and detaches cleanly.
    private func masterBluRayUDF250Image(
        sourceDirectory: URL,
        volumeName: String,
        workDir: URL
    ) async -> URL? {
        let sizeBytes = directorySizeBytes(at: sourceDirectory)
        // Add 15% + 64 MB overhead for UDF 2.50 metadata partition duplication.
        let imageMB = max(128, Int((Double(sizeBytes) * 1.15) / (1024.0 * 1024.0)) + 64)
        let rawImage = workDir.appendingPathComponent("bd_udf250.cdr")

        appendLog("估算源目录体积：\(sizeBytes / (1024 * 1024)) MB -> 创建 \(imageMB) MB 空白镜像")
        let createCode = await runStreamingProcess(
            executable: "/usr/bin/hdiutil",
            arguments: ["create", "-size", "\(imageMB)m", "-fs", "NONE", "-layout", "NONE", "-type", "UDTO", "-o", rawImage.path]
        )
        guard createCode == 0 else {
            lastError = "创建空白母盘镜像失败 (hdiutil exit \(createCode))"
            return nil
        }

        // Attach raw image without mounting so we can run /sbin/newfs_udf -r 2.50.
        let attachResult = await runCaptureProcess(
            executable: "/usr/bin/hdiutil",
            arguments: ["attach", "-nomount", rawImage.path]
        )
        guard attachResult.exitCode == 0,
              let devNode = String(data: attachResult.outputData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
                .first
                .map(String.init) else {
            lastError = "无法挂载空白镜像设备节点进行 UDF 2.50 格式化。"
            return nil
        }

        let rawDev = devNode.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        let udfArgs = UDFMasteringSpec.bluRayNewfsUDFArguments(volumeName: volumeName, rawDevicePath: rawDev)
        let formatCode = await runStreamingProcess(executable: "/sbin/newfs_udf", arguments: udfArgs)
        guard formatCode == 0 else {
            _ = await runCaptureProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", devNode])
            lastError = "UDF 2.50 格式化失败 (/sbin/newfs_udf exit \(formatCode))"
            return nil
        }

        // Mount formatted UDF 2.50 image invisibly (-nobrowse) and copy with COPYFILE_DISABLE=1.
        let mountPoint = workDir.appendingPathComponent("udf_mount", isDirectory: true)
        try? FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let mountCode = await runStreamingProcess(
            executable: "/sbin/mount_udf",
            arguments: ["-o", "nobrowse", devNode, mountPoint.path]
        )
        guard mountCode == 0 else {
            _ = await runCaptureProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", devNode])
            lastError = "无法挂载已格式化的 UDF 2.50 镜像。"
            return nil
        }

        let copyCode = await runStreamingProcess(
            executable: "/usr/bin/ditto",
            arguments: ["--norsrc", "--noextattr", sourceDirectory.path, mountPoint.path],
            extraEnvironment: ["COPYFILE_DISABLE": "1"]
        )

        // Strip any macOS metadata artifacts before detaching.
        for forbidden in UDFMasteringSpec.forbiddenStagingEntries {
            let item = mountPoint.appendingPathComponent(forbidden)
            try? FileManager.default.removeItem(at: item)
        }

        _ = await runCaptureProcess(executable: "/usr/bin/hdiutil", arguments: ["detach", devNode])

        guard copyCode == 0 else {
            lastError = "复制文件到 UDF 2.50 镜像失败 (ditto exit \(copyCode))"
            return nil
        }
        return rawImage
    }

    private func sanitizedVolumeName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "BD_VIDEO" : String(trimmed.prefix(32))
    }

    private func directorySizeBytes(at url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += UInt64(max(0, size))
            }
        }
        return total
    }

    private func runStreamingProcess(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:]
    ) async -> Int32 {
        await Task.detached(priority: .utility) { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if !extraEnvironment.isEmpty {
                var env = ProcessInfo.processInfo.environment
                for (k, v) in extraEnvironment { env[k] = v }
                process.environment = env
            }

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            await MainActor.run { self?.activeProcess = process }

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                let lines = text.components(separatedBy: .newlines).filter { !$0.isEmpty }
                Task { @MainActor [weak self] in
                    for line in lines { self?.appendLog(line) }
                }
            }

            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                Task { @MainActor [weak self] in
                    self?.lastError = "无法执行 \(executable)：\(error.localizedDescription)"
                }
                pipe.fileHandleForReading.readabilityHandler = nil
                return -1
            }

            pipe.fileHandleForReading.readabilityHandler = nil
            await MainActor.run { self?.activeProcess = nil }
            return process.terminationStatus
        }.value
    }

    private func runCaptureProcess(executable: String, arguments: [String]) async -> (exitCode: Int32, outputData: Data) {
        await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
                process.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                return (process.terminationStatus, data)
            } catch {
                return (-1, Data())
            }
        }.value
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}
