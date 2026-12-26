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

/// Pure `drutil` command argument builder with optional explicit `-drive` targeting.
public enum DRUtilCommandBuilder {
    public static let defaultExecutable = "/usr/bin/drutil"

    public static func statusXMLArguments(driveSelector: String? = nil) -> [String] {
        var args = ["status"]
        if let driveSelector, !driveSelector.isEmpty {
            args += ["-drive", driveSelector]
        }
        args.append("-xml")
        return args
    }

    public static func burnArguments(
        imagePath: String,
        speed: Int? = nil,
        verify: Bool = true,
        driveSelector: String? = nil
    ) -> [String] {
        var args = ["burn"]
        if let driveSelector, !driveSelector.isEmpty {
            args += ["-drive", driveSelector]
        }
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

    public static func eraseArguments(
        mode: DiscEraseMode,
        driveSelector: String? = nil
    ) -> [String] {
        var args = ["erase"]
        if let driveSelector, !driveSelector.isEmpty {
            args += ["-drive", driveSelector]
        }
        args.append(mode.drutilFlag)
        return args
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

    private var activeCancellation: ProcessCancellationHandle?

    public init() {}

    public func cancelCurrentJob() {
        if let handle = activeCancellation {
            handle.cancel()
            appendLog("已发送终止信号。")
        }
    }

    /// Queries writable blank/erasable media status via `drutil status -xml`.
    public func refreshMediaStatus(driveSelector: String? = nil) async {
        let result = await ProcessRunner.runCapture(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: DRUtilCommandBuilder.statusXMLArguments(driveSelector: driveSelector),
            timeoutSeconds: 10.0
        )
        if result.exitCode == 0, let parsed = DRUtilXMLParser.parseStatus(plistData: result.outputData) {
            mediaStatus = parsed
        }
    }

    /// Executes the verified two-stage Master -> Burn workflow.
    /// Awaits `DriveSessionCoordinator.release` deterministically BEFORE clearing `isRunning`.
    public func runBurn(
        sourceURL: URL,
        sourceKind: BurnSourceKind,
        volumeName: String,
        speed: Int?,
        verify: Bool,
        driveID: String?,
        coordinator: DriveSessionCoordinator,
        driveSelector: String? = nil,
        stagingBaseDirectory: URL? = nil,
        beforeDeviceWrite: (@MainActor () async -> Void)? = nil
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
        await executeBurnWorkflow(
            sourceURL: sourceURL,
            sourceKind: sourceKind,
            volumeName: volumeName,
            speed: speed,
            verify: verify,
            driveSelector: driveSelector,
            stagingBaseDirectory: stagingBaseDirectory,
            beforeDeviceWrite: beforeDeviceWrite
        )

        if let lease {
            await coordinator.release(lease)
        }
        isRunning = false
    }

    private func executeBurnWorkflow(
        sourceURL: URL,
        sourceKind: BurnSourceKind,
        volumeName: String,
        speed: Int?,
        verify: Bool,
        driveSelector: String?,
        stagingBaseDirectory: URL?,
        beforeDeviceWrite: (@MainActor () async -> Void)?
    ) async {
        let baseTemp = stagingBaseDirectory ?? FileManager.default.temporaryDirectory
        let tempWorkDir = baseTemp.appendingPathComponent("mac-bluray-burn-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempWorkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorkDir) }

        let imageToBurn: URL
        switch sourceKind {
        case .existingISO:
            imageToBurn = sourceURL
        case .dvdVideoUDF102:
            let sizeBytes = directorySizeBytes(at: sourceURL)
            let check = UDFMasteringSpec.hasSufficientDiskSpace(at: tempWorkDir, requiredBytes: sizeBytes)
            if !check.sufficient {
                let reqGB = String(format: "%.1f", Double(sizeBytes) / 1_073_741_824.0)
                let availGB = check.availableBytes.map { String(format: "%.1f", Double($0) / 1_073_741_824.0) } ?? "未知"
                lastError = "临时目录剩余空间不足（需要约 \(reqGB) GB + 0.5 GB 余量，当前仅剩 \(availGB) GB）。"
                statusMessage = "空间不足"
                return
            }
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
                statusMessage = "制盘失败"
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
                statusMessage = "制盘失败"
                return
            }
            imageToBurn = mastered
        }

        if let beforeDeviceWrite {
            statusMessage = "正在安全卸载光驱卷…"
            await beforeDeviceWrite()
        }

        statusMessage = "Stage 2: 正在通过 drutil 物理刻录并校验…"
        let burnArgs = DRUtilCommandBuilder.burnArguments(
            imagePath: imageToBurn.path,
            speed: speed,
            verify: verify,
            driveSelector: driveSelector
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
        coordinator: DriveSessionCoordinator,
        driveSelector: String? = nil,
        beforeDeviceWrite: (@MainActor () async -> Void)? = nil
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
        if let beforeDeviceWrite {
            statusMessage = "正在安全卸载光驱卷…"
            await beforeDeviceWrite()
        }

        statusMessage = "正在擦除可擦写光盘…"
        let code = await runStreamingProcess(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: DRUtilCommandBuilder.eraseArguments(mode: mode, driveSelector: driveSelector)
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

    /// Stage 1A: Creates a writable `UDRW` raw image after checking free disk space, attaches
    /// `-nomount -readwrite`, formats with `/sbin/newfs_udf -r 2.50 --dup-meta-part-file`,
    /// copies source contents with `COPYFILE_DISABLE=1`, strips nested macOS metadata recursively,
    /// and guarantees device detachment on every exit path.
    private func masterBluRayUDF250Image(
        sourceDirectory: URL,
        volumeName: String,
        workDir: URL
    ) async -> URL? {
        let sizeBytes = directorySizeBytes(at: sourceDirectory)
        let imageMB = UDFMasteringSpec.recommendedUDF250ImageMB(sourceBytes: sizeBytes)
        let requiredBytes = UInt64(imageMB) * 1024 * 1024

        let spaceCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: workDir, requiredBytes: requiredBytes)
        if !spaceCheck.sufficient {
            let reqGB = String(format: "%.1f", Double(requiredBytes) / 1_073_741_824.0)
            let availGB = spaceCheck.availableBytes.map { String(format: "%.1f", Double($0) / 1_073_741_824.0) } ?? "未知"
            lastError = "临时目录剩余空间不足（制作 UDF 2.50 镜像需要约 \(reqGB) GB + 0.5 GB 余量，当前仅剩 \(availGB) GB）。"
            return nil
        }

        // hdiutil -type UDRW outputs a `.dmg` raw read/write image that attaches read-write for newfs_udf.
        let imageBase = workDir.appendingPathComponent("bd_udf250")
        let rawImage = workDir.appendingPathComponent("bd_udf250.dmg")

        appendLog("估算源目录体积：\(sizeBytes / (1024 * 1024)) MB -> 创建 \(imageMB) MB 可写母盘镜像")
        let createCode = await runStreamingProcess(
            executable: "/usr/bin/hdiutil",
            arguments: UDFMasteringSpec.bluRayWritableImageCreateArguments(
                sizeMB: imageMB,
                outputImagePath: imageBase.path
            )
        )
        guard createCode == 0, FileManager.default.fileExists(atPath: rawImage.path) else {
            lastError = "创建空白母盘镜像失败 (hdiutil exit \(createCode))"
            return nil
        }

        // Attach writable raw image without mounting so we can run /sbin/newfs_udf -r 2.50.
        let attachResult = await ProcessRunner.runCapture(
            executable: "/usr/bin/hdiutil",
            arguments: ["attach", "-nomount", "-readwrite", rawImage.path],
            timeoutSeconds: 30.0
        )
        guard attachResult.exitCode == 0,
              let devNode = attachResult.outputString
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
                .first
                .map(String.init) else {
            lastError = "无法以读写模式挂载空白镜像设备节点进行 UDF 2.50 格式化。"
            return nil
        }

        let rawDev = devNode.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        let udfArgs = UDFMasteringSpec.bluRayNewfsUDFArguments(volumeName: volumeName, rawDevicePath: rawDev)
        let formatCode = await runStreamingProcess(executable: "/sbin/newfs_udf", arguments: udfArgs)
        guard formatCode == 0 else {
            await detachDiskImage(devNode: devNode)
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
            await detachDiskImage(devNode: devNode)
            lastError = "无法挂载已格式化的 UDF 2.50 镜像。"
            return nil
        }

        let copyCode = await runStreamingProcess(
            executable: "/usr/bin/ditto",
            arguments: ["--norsrc", "--noextattr", sourceDirectory.path, mountPoint.path],
            extraEnvironment: ["COPYFILE_DISABLE": "1"]
        )

        // Recursively strip nested .DS_Store, ._* AppleDouble, and Spotlight artifacts before detaching.
        let stripped = UDFMasteringSpec.stripMetadataArtifacts(in: mountPoint)
        if stripped > 0 {
            appendLog("已递归清理 \(stripped) 个 macOS 元数据文件。")
        }

        await detachDiskImage(devNode: devNode)

        guard copyCode == 0 else {
            lastError = "复制文件到 UDF 2.50 镜像失败 (ditto exit \(copyCode))"
            return nil
        }
        return rawImage
    }

    private func detachDiskImage(devNode: String) async {
        let normal = await ProcessRunner.runCapture(
            executable: "/usr/bin/hdiutil",
            arguments: ["detach", devNode],
            timeoutSeconds: 15.0
        )
        if normal.exitCode != 0 {
            _ = await ProcessRunner.runCapture(
                executable: "/usr/bin/hdiutil",
                arguments: ["detach", "-force", devNode],
                timeoutSeconds: 15.0
            )
        }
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
        let cancellation = ProcessCancellationHandle()
        activeCancellation = cancellation

        let result = await ProcessRunner.runStreaming(
            executable: executable,
            arguments: arguments,
            extraEnvironment: extraEnvironment,
            cancellation: cancellation
        ) { [weak self] line in
            Task { @MainActor [weak self] in
                self?.appendLog(line)
            }
        }

        activeCancellation = nil
        if let launchError = result.launchError {
            lastError = "无法执行 \(executable)：\(launchError)"
            return -1
        }
        return result.exitCode
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}
