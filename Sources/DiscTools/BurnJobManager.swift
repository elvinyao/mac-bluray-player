import Combine
import DiscCore
import Foundation

/// Mastering mode for Phase 5 optical disc burning (never uses `xorriso` for UDF).
public enum BurnSourceKind: String, Sendable, Codable, Equatable, CaseIterable {
    case bdmvUDF250 = "蓝光 BDMV (UDF 2.50)"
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

/// Pure `drutil(1)` command argument builder with compliant `-drive <sel>` placement BEFORE the verb
/// and deterministic selector generation (never emitting BSD device names like `"disk4"`).
public enum DRUtilCommandBuilder {
    public static let defaultExecutable = "/usr/bin/drutil"

    /// Returns `true` if `value` is a macOS BSD device name (e.g. `disk4`, `disk4s1`, `/dev/disk4`, `/dev/rdisk4`),
    /// which `drutil(1)` rejects as a `-drive` selector.
    public static func isBSDDeviceName(_ value: String) -> Bool {
        var trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("/dev/") {
            trimmed.removeFirst("/dev/".count)
        }
        if trimmed.hasPrefix("r") {
            trimmed.removeFirst()
        }
        guard trimmed.hasPrefix("disk") else { return false }
        let suffix = trimmed.dropFirst("disk".count)
        guard let first = suffix.first, first.isNumber else { return false }
        for ch in suffix {
            if !ch.isNumber && ch != "s" {
                return false
            }
        }
        return true
    }

    /// Builds a valid `drutil(1)` `-drive` selector for `drive`.
    /// Prefers the drive's exact `"VENDOR MODEL"` string when unique; falls back to a 1-based drive index
    /// within `allDrives` when vendor/model is missing or duplicated across identical drives.
    /// Never returns a BSD name like `"disk4"`.
    public static func driveSelector(
        for drive: OpticalDrive,
        in allDrives: [OpticalDrive] = []
    ) -> String? {
        let vendor = drive.vendor.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = drive.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let hardwareParts = [vendor, model].filter { !$0.isEmpty && !isBSDDeviceName($0) }
        let hardwareName = hardwareParts.joined(separator: " ")

        if !hardwareName.isEmpty {
            let duplicateCount = allDrives.filter { other in
                let ov = other.vendor.trimmingCharacters(in: .whitespacesAndNewlines)
                let om = other.model.trimmingCharacters(in: .whitespacesAndNewlines)
                let otherName = [ov, om].filter { !$0.isEmpty && !isBSDDeviceName($0) }.joined(separator: " ")
                return otherName.caseInsensitiveCompare(hardwareName) == .orderedSame
            }.count

            if duplicateCount <= 1 {
                return hardwareName
            }
        }

        if let index = allDrives.firstIndex(where: { $0.id == drive.id }) {
            return "\(index + 1)"
        }
        return nil
    }

    /// `drutil [-drive <sel>] status -xml`
    public static func statusXMLArguments(driveSelector: String? = nil) -> [String] {
        var args: [String] = []
        if let sel = normalizedSelector(driveSelector) {
            args += ["-drive", sel]
        }
        args += ["status", "-xml"]
        return args
    }

    /// `drutil [-drive <sel>] burn [-verify|-noverify] [-speed <N>] <imagePath>`
    public static func burnArguments(
        imagePath: String,
        speed: Int? = nil,
        verify: Bool = true,
        driveSelector: String? = nil
    ) -> [String] {
        var args: [String] = []
        if let sel = normalizedSelector(driveSelector) {
            args += ["-drive", sel]
        }
        args.append("burn")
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

    /// `drutil [-drive <sel>] erase <quick|full>`
    public static func eraseArguments(
        mode: DiscEraseMode,
        driveSelector: String? = nil
    ) -> [String] {
        var args: [String] = []
        if let sel = normalizedSelector(driveSelector) {
            args += ["-drive", sel]
        }
        args += ["erase", mode.drutilFlag]
        return args
    }

    private static func normalizedSelector(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Pure plist XML parser for `drutil status -xml`.
public enum DRUtilXMLParser {
    public static func parseStatus(plistData: Data) -> DRUtilMediaStatus? {
        guard !plistData.isEmpty,
              let obj = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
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
        let freeBlocks = (mediaInfo["DRDeviceMediaSpaceFreeKey"] as? NSNumber)?.intValue
            ?? (mediaInfo["DRDeviceMediaFreeSpaceKey"] as? NSNumber)?.intValue
        if let blocks = freeBlocks, blocks >= 0 {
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
    private var isJobCancelled: Bool = false
    private var activeMountedDeviceNodes: Set<String> = []
    private var activeTempWorkDirs: Set<URL> = []

    public init() {}

    public func cancelCurrentJob() {
        isJobCancelled = true
        if let handle = activeCancellation {
            handle.cancel()
        }
        if isRunning {
            statusMessage = "正在取消并清理临时镜像…"
            appendLog("已收到取消请求，将中止后续阶段并清理暂存镜像。")
        }
    }

    /// Terminates any in-flight burn/mastering process and best-effort detaches mounted staging images
    /// and deletes 25–50 GB temporary mastering directories during app shutdown.
    public func shutdown() {
        isJobCancelled = true
        activeCancellation?.cancel()
        activeCancellation = nil

        let devicesToDetach = Array(activeMountedDeviceNodes)
        activeMountedDeviceNodes.removeAll()
        for devNode in devicesToDetach {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            proc.arguments = ["detach", "-force", devNode]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                proc.waitUntilExit()
            }
        }

        let dirsToRemove = Array(activeTempWorkDirs)
        activeTempWorkDirs.removeAll()
        for dir in dirsToRemove {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Queries writable blank/erasable media status via `drutil [-drive <sel>] status -xml`.
    /// Uses `mergeStderr: false` so warnings never corrupt XML parsing, and clears stale `mediaStatus` on error.
    @discardableResult
    public func refreshMediaStatus(driveSelector: String? = nil) async -> DRUtilMediaStatus? {
        let result = await ProcessRunner.runCapture(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: DRUtilCommandBuilder.statusXMLArguments(driveSelector: driveSelector),
            timeoutSeconds: 10.0,
            mergeStderr: false
        )
        if let launchError = result.launchError {
            mediaStatus = nil
            lastError = "无法执行 drutil：\(launchError)"
            return nil
        }
        if result.timedOut {
            mediaStatus = nil
            lastError = "读取光驱介质状态超时（请检查光驱连接）。"
            return nil
        }
        guard result.exitCode == 0,
              let parsed = DRUtilXMLParser.parseStatus(plistData: result.outputData) else {
            mediaStatus = nil
            let stderrHint = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stderrHint.isEmpty {
                lastError = "读取介质状态失败：\(stderrHint)"
            } else {
                lastError = "未能读取光驱介质信息（exit \(result.exitCode)），请确认已插入光盘。"
            }
            return nil
        }
        mediaStatus = parsed
        lastError = nil
        return parsed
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

        var lease: DriveLease?
        if let driveID {
            do {
                lease = try await coordinator.acquire(driveID: driveID, role: .burning)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }

        isJobCancelled = false
        lastError = nil
        logLines = ["==> 开始刻录流程 (\(sourceKind.rawValue))"]
        isRunning = true

        if let validatedSelector = validateRequiredDriveSelector(driveSelector, operationName: "刻录") {
            await executeBurnWorkflow(
                sourceURL: sourceURL,
                sourceKind: sourceKind,
                volumeName: volumeName,
                speed: speed,
                verify: verify,
                driveSelector: validatedSelector,
                stagingBaseDirectory: stagingBaseDirectory,
                beforeDeviceWrite: beforeDeviceWrite
            )
        } else {
            statusMessage = "目标光驱无效"
        }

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
        driveSelector: String,
        stagingBaseDirectory: URL?,
        beforeDeviceWrite: (@MainActor () async -> Void)?
    ) async {
        let baseTemp = stagingBaseDirectory ?? FileManager.default.temporaryDirectory
        let tempWorkDir = baseTemp.appendingPathComponent("mac-bluray-burn-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempWorkDir, withIntermediateDirectories: true)
        } catch {
            lastError = "无法创建临时制盘目录：\(error.localizedDescription)"
            statusMessage = "初始化失败"
            return
        }
        activeTempWorkDirs.insert(tempWorkDir)
        defer {
            activeTempWorkDirs.remove(tempWorkDir)
            try? FileManager.default.removeItem(at: tempWorkDir)
        }

        let imageToBurn: URL
        switch sourceKind {
        case .existingISO:
            do {
                try UDFMasteringSpec.validateISOFile(at: sourceURL)
            } catch {
                lastError = error.localizedDescription
                statusMessage = "源镜像无效"
                return
            }
            imageToBurn = sourceURL

        case .dvdVideoUDF102:
            let layout: DiscMasteringLayout
            do {
                layout = try UDFMasteringSpec.resolveMasteringLayout(
                    sourceURL: sourceURL,
                    requiredFolderName: "VIDEO_TS"
                )
            } catch {
                lastError = error.localizedDescription
                statusMessage = "目录结构校验失败"
                return
            }

            if isCancelledNow() {
                statusMessage = "任务已取消"
                return
            }

            statusMessage = "Stage 1: 正在统计 VIDEO_TS 源体积…"
            let sizeBytes = await Task.detached(priority: .utility) {
                UDFMasteringSpec.directorySizeBytes(at: sourceURL)
            }.value

            if isCancelledNow() {
                statusMessage = "任务已取消"
                return
            }

            // Wrapping a directly selected VIDEO_TS folder copies it into a parent staging root before makehybrid.
            let requiredStagingBytes: UInt64
            if case .selectedFolderItself = layout {
                let (doubled, overflow) = sizeBytes.addingReportingOverflow(sizeBytes)
                requiredStagingBytes = overflow ? UInt64.max : doubled
            } else {
                requiredStagingBytes = sizeBytes
            }

            let check = UDFMasteringSpec.hasSufficientDiskSpace(at: tempWorkDir, requiredBytes: requiredStagingBytes)
            if !check.sufficient {
                let reqGB = String(format: "%.1f", Double(requiredStagingBytes) / 1_073_741_824.0)
                let availGB = check.availableBytes.map { String(format: "%.1f", Double($0) / 1_073_741_824.0) } ?? "未知"
                lastError = "临时目录剩余空间不足（需要约 \(reqGB) GB + 0.5 GB 余量，当前仅剩 \(availGB) GB）。"
                statusMessage = "空间不足"
                return
            }

            let hybridInputDir: URL
            switch layout {
            case .rootContainsFolder:
                hybridInputDir = sourceURL
            case let .selectedFolderItself(requiredFolderName):
                statusMessage = "Stage 1: 正在整理 DVD-Video 根目录结构 (/\(requiredFolderName)/)…"
                let dvdRoot = tempWorkDir.appendingPathComponent("dvd_root", isDirectory: true)
                let destFolder = dvdRoot.appendingPathComponent(requiredFolderName, isDirectory: true)
                try? FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
                let copyCode = await runStreamingProcess(
                    executable: "/usr/bin/ditto",
                    arguments: ["--norsrc", "--noextattr", sourceURL.path, destFolder.path],
                    extraEnvironment: ["COPYFILE_DISABLE": "1"],
                    timeoutSeconds: 3600
                )
                if isCancelledNow() {
                    statusMessage = "任务已取消"
                    return
                }
                guard copyCode == 0 else {
                    lastError = "整理 DVD-Video 目录结构失败 (ditto exit \(copyCode))"
                    statusMessage = "制盘失败"
                    return
                }
                _ = await Task.detached(priority: .utility) {
                    UDFMasteringSpec.stripMetadataArtifacts(in: dvdRoot)
                }.value
                hybridInputDir = dvdRoot
            }

            if isCancelledNow() {
                statusMessage = "任务已取消"
                return
            }

            statusMessage = "Stage 1: 生成 DVD-Video (UDF 1.02 + ISO) 镜像…"
            let outISO = tempWorkDir.appendingPathComponent("dvd_master.iso")
            let args = UDFMasteringSpec.dvdVideoHybridArguments(
                sourceDirectory: hybridInputDir.path,
                outputISOPath: outISO.path,
                volumeName: sanitizedVolumeName(volumeName)
            )
            let code = await runStreamingProcess(
                executable: "/usr/bin/hdiutil",
                arguments: args,
                timeoutSeconds: 7200
            )
            if isCancelledNow() {
                statusMessage = "任务已取消"
                return
            }
            guard code == 0 else {
                lastError = "DVD-Video 镜像制作失败 (hdiutil exit \(code))"
                statusMessage = "制盘失败"
                return
            }
            imageToBurn = outISO

        case .bdmvUDF250:
            let layout: DiscMasteringLayout
            do {
                layout = try UDFMasteringSpec.resolveMasteringLayout(
                    sourceURL: sourceURL,
                    requiredFolderName: "BDMV"
                )
            } catch {
                lastError = error.localizedDescription
                statusMessage = "目录结构校验失败"
                return
            }

            statusMessage = "Stage 1: 使用 /sbin/newfs_udf -r 2.50 制作蓝光镜像…"
            guard let mastered = await masterBluRayUDF250Image(
                sourceDirectory: sourceURL,
                layout: layout,
                volumeName: sanitizedVolumeName(volumeName),
                workDir: tempWorkDir
            ) else {
                statusMessage = isCancelledNow() ? "任务已取消" : "制盘失败"
                return
            }
            imageToBurn = mastered
        }

        if isCancelledNow() {
            statusMessage = "任务已取消"
            return
        }

        // Verify blank disc capacity before committing to physical burn.
        let imageBytes = fileSizeBytes(at: imageToBurn)
        let priorFreeMB = mediaStatus?.freeSpaceMB
        let freshStatus = await refreshMediaStatus(driveSelector: driveSelector)
        if isCancelledNow() {
            statusMessage = "任务已取消"
            return
        }
        if let freeMB = freshStatus?.freeSpaceMB ?? priorFreeMB,
           !UDFMasteringSpec.fitsOnDisc(imageBytes: imageBytes, discFreeSpaceMB: freeMB) {
            let imageMB = Int((imageBytes + 1024 * 1024 - 1) / (1024 * 1024))
            lastError = "镜像体积（约 \(imageMB) MB）超出当前光盘可用容量（\(freeMB) MB），已中止刻录。"
            statusMessage = "光盘容量不足"
            return
        }
        // Clear any non-fatal mediaStatus warning before Stage 2 if user inserted blank media directly.
        lastError = nil

        if let beforeDeviceWrite {
            if isCancelledNow() {
                statusMessage = "任务已取消"
                return
            }
            statusMessage = "正在安全卸载光驱卷…"
            await beforeDeviceWrite()
        }

        if isCancelledNow() {
            statusMessage = "任务已取消"
            return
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
            arguments: burnArgs,
            timeoutSeconds: 14_400
        )
        if isCancelledNow() {
            statusMessage = "任务已取消"
            return
        }
        if burnCode == 0 {
            statusMessage = "刻录并校验完成！"
            appendLog("✓ 物理刻录成功完成。")
        } else {
            lastError = "drutil 刻录失败 (exit \(burnCode))，请检查空白光盘状态与日志。"
            statusMessage = "刻录失败"
        }
    }

    /// Erases a rewritable BD-RE / DVD-RW disc. Must ONLY be invoked after explicit user confirmation
    /// with a validated target drive selector (never allows bare `drutil erase`).
    public func runErase(
        mode: DiscEraseMode,
        driveID: String?,
        coordinator: DriveSessionCoordinator,
        driveSelector: String? = nil,
        beforeDeviceWrite: (@MainActor () async -> Void)? = nil
    ) async {
        guard !isRunning else { return }

        var lease: DriveLease?
        if let driveID {
            do {
                lease = try await coordinator.acquire(driveID: driveID, role: .burning)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }

        isJobCancelled = false
        lastError = nil
        logLines = ["==> 开始擦除光盘 (\(mode.rawValue))"]
        isRunning = true

        guard let validatedSelector = validateRequiredDriveSelector(driveSelector, operationName: "擦除") else {
            if let lease {
                await coordinator.release(lease)
            }
            isRunning = false
            statusMessage = "目标光驱无效"
            return
        }

        if let beforeDeviceWrite, !isCancelledNow() {
            statusMessage = "正在安全卸载光驱卷…"
            await beforeDeviceWrite()
        }

        if isCancelledNow() {
            if let lease {
                await coordinator.release(lease)
            }
            isRunning = false
            statusMessage = "任务已取消"
            return
        }

        statusMessage = "正在擦除可擦写光盘…"
        let code = await runStreamingProcess(
            executable: DRUtilCommandBuilder.defaultExecutable,
            arguments: DRUtilCommandBuilder.eraseArguments(mode: mode, driveSelector: validatedSelector),
            timeoutSeconds: 7200
        )
        if let lease {
            await coordinator.release(lease)
        }
        isRunning = false

        if isCancelledNow() {
            statusMessage = "任务已取消"
        } else if code == 0 {
            statusMessage = "光盘擦除完成"
            appendLog("✓ 擦除完成。")
        } else {
            lastError = "擦除失败 (drutil exit \(code))"
            statusMessage = "擦除失败"
        }
    }

    /// Stage 1A: Creates a writable UDIF raw image after checking free disk space, attaches
    /// `-nomount -readwrite`, formats with `/sbin/newfs_udf -r 2.50 --dup-meta-part-file`,
    /// re-attaches unprivileged via `hdiutil attach -readwrite -nobrowse -mountpoint`,
    /// copies source contents preserving `/BDMV/` at disc root with `COPYFILE_DISABLE=1`,
    /// strips nested macOS metadata recursively off `@MainActor`, and guarantees device detachment.
    private func masterBluRayUDF250Image(
        sourceDirectory: URL,
        layout: DiscMasteringLayout,
        volumeName: String,
        workDir: URL
    ) async -> URL? {
        if isCancelledNow() { return nil }

        statusMessage = "Stage 1: 正在统计 BDMV 源目录体积…"
        let sizeBytes = await Task.detached(priority: .utility) {
            UDFMasteringSpec.directorySizeBytes(at: sourceDirectory)
        }.value

        if isCancelledNow() { return nil }

        let imageMB = UDFMasteringSpec.recommendedUDF250ImageMB(sourceBytes: sizeBytes)
        let (requiredBytes, multOverflow) = UInt64(imageMB).multipliedReportingOverflow(by: 1024 * 1024)
        let safeRequiredBytes = multOverflow ? UInt64.max : requiredBytes

        if let knownFreeMB = mediaStatus?.freeSpaceMB,
           !UDFMasteringSpec.fitsOnDisc(imageBytes: safeRequiredBytes, discFreeSpaceMB: knownFreeMB) {
            lastError = "预计 UDF 2.50 镜像体积（\(imageMB) MB）超出当前光盘可用容量（\(knownFreeMB) MB），已中止制盘。"
            return nil
        }

        let spaceCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: workDir, requiredBytes: safeRequiredBytes)
        if !spaceCheck.sufficient {
            let reqGB = String(format: "%.1f", Double(safeRequiredBytes) / 1_073_741_824.0)
            let availGB = spaceCheck.availableBytes.map { String(format: "%.1f", Double($0) / 1_073_741_824.0) } ?? "未知"
            lastError = "临时目录剩余空间不足（制作 UDF 2.50 镜像需要约 \(reqGB) GB + 0.5 GB 余量，当前仅剩 \(availGB) GB）。"
            return nil
        }

        if isCancelledNow() { return nil }

        // hdiutil create -type UDIF outputs a writable `.dmg` raw image ready for newfs_udf.
        let imageBase = workDir.appendingPathComponent("bd_udf250")
        let rawImage = workDir.appendingPathComponent("bd_udf250.dmg")

        appendLog("估算源目录体积：\(sizeBytes / (1024 * 1024)) MB -> 创建 \(imageMB) MB 可写母盘镜像")
        let createCode = await runStreamingProcess(
            executable: "/usr/bin/hdiutil",
            arguments: UDFMasteringSpec.bluRayWritableImageCreateArguments(
                sizeMB: imageMB,
                outputImagePath: imageBase.path
            ),
            timeoutSeconds: 1800
        )
        if isCancelledNow() { return nil }
        guard createCode == 0, FileManager.default.fileExists(atPath: rawImage.path) else {
            lastError = "创建空白母盘镜像失败 (hdiutil exit \(createCode))"
            return nil
        }

        // Attach writable raw image without mounting so we can run /sbin/newfs_udf -r 2.50.
        if isCancelledNow() { return nil }
        let attachResult = await ProcessRunner.runCapture(
            executable: "/usr/bin/hdiutil",
            arguments: UDFMasteringSpec.bluRayAttachNoMountArguments(imagePath: rawImage.path),
            timeoutSeconds: 30.0,
            mergeStderr: false
        )
        guard attachResult.exitCode == 0,
              let formatDevNode = UDFMasteringSpec.parseAttachedDeviceNode(from: attachResult.outputString) else {
            lastError = "无法以读写模式挂载空白镜像设备节点进行 UDF 2.50 格式化。"
            return nil
        }
        activeMountedDeviceNodes.insert(formatDevNode)

        if isCancelledNow() {
            await detachDiskImage(devNode: formatDevNode)
            return nil
        }

        let rawDev = formatDevNode.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
        let udfArgs = UDFMasteringSpec.bluRayNewfsUDFArguments(volumeName: volumeName, rawDevicePath: rawDev)
        let formatCode = await runStreamingProcess(
            executable: "/sbin/newfs_udf",
            arguments: udfArgs,
            timeoutSeconds: 600
        )
        // Always detach the unmounted raw device node before re-attaching with -mountpoint.
        await detachDiskImage(devNode: formatDevNode)

        if isCancelledNow() { return nil }
        guard formatCode == 0 else {
            lastError = "UDF 2.50 格式化失败 (/sbin/newfs_udf exit \(formatCode))"
            return nil
        }

        // Mount formatted UDF 2.50 image unprivileged via hdiutil attach -nobrowse -mountpoint.
        let mountPoint = workDir.appendingPathComponent("udf_mount", isDirectory: true)
        try? FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

        let mountResult = await ProcessRunner.runCapture(
            executable: "/usr/bin/hdiutil",
            arguments: UDFMasteringSpec.bluRayMountArguments(
                imagePath: rawImage.path,
                mountPoint: mountPoint.path
            ),
            timeoutSeconds: 30.0,
            mergeStderr: false
        )
        guard mountResult.exitCode == 0,
              let mountedDevNode = UDFMasteringSpec.parseAttachedDeviceNode(from: mountResult.outputString) else {
            let errDetail = mountResult.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            lastError = errDetail.isEmpty
                ? "无法通过 hdiutil 挂载已格式化的 UDF 2.50 镜像。"
                : "无法挂载 UDF 2.50 镜像：\(errDetail)"
            return nil
        }
        activeMountedDeviceNodes.insert(mountedDevNode)

        if isCancelledNow() {
            await detachDiskImage(devNode: mountedDevNode)
            return nil
        }

        let copyDestination = UDFMasteringSpec.destinationDirectory(in: mountPoint, for: layout)
        if copyDestination != mountPoint {
            try? FileManager.default.createDirectory(at: copyDestination, withIntermediateDirectories: true)
        }

        statusMessage = "Stage 1: 正在写入 BDMV 内容至 UDF 2.50 镜像…"
        let copyCode = await runStreamingProcess(
            executable: "/usr/bin/ditto",
            arguments: ["--norsrc", "--noextattr", sourceDirectory.path, copyDestination.path],
            extraEnvironment: ["COPYFILE_DISABLE": "1"],
            timeoutSeconds: 7200
        )

        if !isCancelledNow() && copyCode == 0 {
            statusMessage = "Stage 1: 正在清理 macOS 元数据文件…"
            let stripped = await Task.detached(priority: .utility) {
                UDFMasteringSpec.stripMetadataArtifacts(in: mountPoint)
            }.value
            if stripped > 0 {
                appendLog("已递归清理 \(stripped) 个 macOS 元数据文件。")
            }
        }

        await detachDiskImage(devNode: mountedDevNode)

        if isCancelledNow() { return nil }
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
            timeoutSeconds: 15.0,
            mergeStderr: false
        )
        if normal.exitCode != 0 {
            _ = await ProcessRunner.runCapture(
                executable: "/usr/bin/hdiutil",
                arguments: ["detach", "-force", devNode],
                timeoutSeconds: 15.0,
                mergeStderr: false
            )
        }
        activeMountedDeviceNodes.remove(devNode)
    }

    private func validateRequiredDriveSelector(_ driveSelector: String?, operationName: String) -> String? {
        guard let trimmed = driveSelector?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            lastError = "未指定目标光驱，已中止\(operationName)以防误操作其他光驱。"
            return nil
        }
        if DRUtilCommandBuilder.isBSDDeviceName(trimmed) {
            lastError = "无效的 drutil 光驱选择器 '\(trimmed)'（drutil 不接受 BSD 设备名）。"
            return nil
        }
        return trimmed
    }

    private func isCancelledNow() -> Bool {
        isJobCancelled || Task.isCancelled
    }

    private func fileSizeBytes(at url: URL) -> UInt64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let num = attrs?[.size] as? NSNumber, num.int64Value > 0 {
            return num.uint64Value
        }
        return 0
    }

    private func sanitizedVolumeName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "BD_VIDEO" : String(trimmed.prefix(32))
    }

    private func runStreamingProcess(
        executable: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        timeoutSeconds: TimeInterval = 7200
    ) async -> Int32 {
        if isCancelledNow() {
            return -15
        }
        let cancellation = ProcessCancellationHandle()
        activeCancellation = cancellation

        let result = await ProcessRunner.runStreaming(
            executable: executable,
            arguments: arguments,
            extraEnvironment: extraEnvironment,
            timeoutSeconds: timeoutSeconds,
            cancellation: cancellation
        ) { [weak self] line in
            Task { @MainActor [weak self] in
                self?.appendLog(line)
            }
        }

        activeCancellation = nil
        if result.timedOut {
            lastError = "进程 \(URL(fileURLWithPath: executable).lastPathComponent) 执行超时，已自动终止。"
            return -15
        }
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
