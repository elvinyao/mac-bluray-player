#if canImport(Darwin)
import Darwin
#endif
import DiscCore
import Foundation

/// Builds verified `makemkvcon` CLI arguments and resolves executable paths for Phase 5 ripping and decryption backups.
public enum MakeMKVCommandBuilder {
    public static let defaultExecutable = "/Applications/MakeMKV.app/Contents/MacOS/makemkvcon"

    /// Candidate `makemkvcon` executable locations in priority order.
    public static func candidateExecutables(
        environment: [String: String] = ProcessRunner.environmentSnapshot(),
        homeDirectory: String = NSHomeDirectory()
    ) -> [String] {
        var candidates: [String] = [defaultExecutable]
        if !homeDirectory.isEmpty {
            let trimmedHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
                ? String(homeDirectory.dropLast())
                : homeDirectory
            let userAppPath = "\(trimmedHome)/Applications/MakeMKV.app/Contents/MacOS/makemkvcon"
            if !candidates.contains(userAppPath) {
                candidates.append(userAppPath)
            }
        }
        for prefix in EnvironmentDoctor.homebrewSearchPrefixes(environment: environment) {
            let brewPath = "\(prefix)/bin/makemkvcon"
            if !candidates.contains(brewPath) {
                candidates.append(brewPath)
            }
        }
        return candidates
    }

    /// Dynamically resolves an executable `makemkvcon` binary across `/Applications`, `~/Applications`,
    /// and Homebrew prefixes (`HOMEBREW_PREFIX`, `/opt/homebrew`, `/usr/local`).
    public static func resolveExecutable(
        environment: [String: String] = ProcessRunner.environmentSnapshot(),
        homeDirectory: String = NSHomeDirectory()
    ) -> String? {
        let fm = FileManager.default
        return candidateExecutables(environment: environment, homeDirectory: homeDirectory)
            .first(where: { fm.isExecutableFile(atPath: $0) })
    }

    /// Sanitizes a user-provided backup folder name so it can never perform path traversal (`/` / `\` / `..`).
    public static func sanitizeBackupFolderName(
        _ rawName: String,
        fallback: String? = nil
    ) -> String {
        let cleaned = rawName.replacingOccurrences(of: "\0", with: "")
        let rawSegments = cleaned.components(separatedBy: CharacterSet(charactersIn: "/\\"))
        var safeSegments: [String] = []
        for segment in rawSegments {
            var part = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if part.isEmpty || part == "." || part == ".." {
                continue
            }
            part = part.replacingOccurrences(of: ":", with: "_")
            while part.contains("..") {
                part = part.replacingOccurrences(of: "..", with: "_")
            }
            while part.hasPrefix(".") {
                part.removeFirst()
            }
            part = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty && !part.allSatisfy({ $0 == "_" }) {
                safeSegments.append(part)
            }
        }

        let joined = safeSegments.joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.isEmpty {
            return fallback ?? "BD_BACKUP_\(Int(Date().timeIntervalSince1970))"
        }
        return String(joined.prefix(128))
    }

    /// Probe optical drives, LibreDrive status, and MakeMKV license/beta-key health in robot mode.
    public static func infoListArguments() -> [String] {
        ["-r", "--progress=-same", "info", "list"]
    }

    /// Decrypt and back up a full disc (`disc:<index>`) to a brand-new output directory.
    /// Always passes `--minlength=0` so ~90s Japanese anime NCOP/NCED titles are never silently skipped.
    public static func backupArguments(discIndex: Int, outputDirectory: String) -> [String] {
        [
            "-r",
            "--progress=-same",
            "--decrypt",
            "--minlength=0",
            "backup",
            "disc:\(discIndex)",
            outputDirectory
        ]
    }

    /// Extract a specific title (or `"all"`) to lossless MKV using `--minlength=0`.
    public static func mkvArguments(
        discIndex: Int,
        titleSelector: String = "all",
        outputDirectory: String
    ) -> [String] {
        [
            "-r",
            "--progress=-same",
            "--minlength=0",
            "mkv",
            "disc:\(discIndex)",
            titleSelector,
            outputDirectory
        ]
    }
}

/// Resolved directory layout for Blu-ray (`BDMV`) or DVD-Video (`VIDEO_TS`) mastering so the required
/// root folder is never flattened onto disc root.
public enum DiscMasteringLayout: Equatable, Sendable {
    /// User picked a parent folder already containing `<requiredFolderName>/` at its root.
    case rootContainsFolder(requiredFolderName: String)
    /// User picked `<requiredFolderName>` itself; staging must wrap it inside `<discRoot>/<requiredFolderName>`.
    case selectedFolderItself(requiredFolderName: String)
}

/// Validation errors thrown before optical disc mastering begins.
public enum DiscMasteringValidationError: Error, LocalizedError, Equatable, Sendable {
    case sourceNotFound(String)
    case sourceNotDirectory(String)
    case missingRequiredStructure(expectedFolder: String, selectedPath: String)
    case invalidISOFile(String)

    public var errorDescription: String? {
        switch self {
        case let .sourceNotFound(path):
            return "未找到刻录源路径：\(path)"
        case let .sourceNotDirectory(path):
            return "刻录源必须为文件夹：\(path)"
        case let .missingRequiredStructure(expectedFolder, selectedPath):
            return "所选目录缺少必需的 \(expectedFolder) 结构（请直接选择 \(expectedFolder) 文件夹或其上级目录）：\(selectedPath)"
        case let .invalidISOFile(path):
            return "无效的镜像文件（文件不存在或为目录）：\(path)"
        }
    }
}

/// Builds verified two-stage mastering arguments for Phase 5 Blu-ray (UDF 2.50) and DVD-Video (UDF 1.02) burning.
public enum UDFMasteringSpec {
    /// Arguments for macOS native `/sbin/newfs_udf` to format a standalone-player-compatible UDF 2.50 image.
    public static func bluRayNewfsUDFArguments(volumeName: String, rawDevicePath: String) -> [String] {
        [
            "-r", "2.50",
            "-b", "2048",
            "--dup-meta-part-file",
            "-v", volumeName,
            rawDevicePath
        ]
    }

    /// Arguments for `hdiutil makehybrid` to create a DVD-Video UDF 1.02 + ISO 9660 hybrid image.
    public static func dvdVideoHybridArguments(
        sourceDirectory: String,
        outputISOPath: String,
        volumeName: String
    ) -> [String] {
        [
            "makehybrid",
            "-udf",
            "-udf-version", "1.02",
            "-iso",
            "-default-volume-name", volumeName,
            "-o", outputISOPath,
            sourceDirectory
        ]
    }

    /// Arguments for `hdiutil create` to allocate a writable unformatted UDIF image ready for `/sbin/newfs_udf -r 2.50`.
    /// Omits `-fs NONE` (invalid for `hdiutil create`) and uses `-type UDIF` (valid create type producing a writable `.dmg`).
    public static func bluRayWritableImageCreateArguments(
        sizeMB: Int,
        outputImagePath: String
    ) -> [String] {
        [
            "create",
            "-size", "\(max(128, sizeMB))m",
            "-layout", "NONE",
            "-type", "UDIF",
            "-ov",
            "-o", outputImagePath
        ]
    }

    /// Arguments for `hdiutil attach` without mounting so `/sbin/newfs_udf` can format the raw block device.
    public static func bluRayAttachNoMountArguments(imagePath: String) -> [String] {
        ["attach", "-nomount", "-readwrite", imagePath]
    }

    /// Arguments for unprivileged mounting of a formatted UDF 2.50 image via `hdiutil attach -nobrowse -mountpoint`.
    public static func bluRayMountArguments(imagePath: String, mountPoint: String) -> [String] {
        ["attach", "-readwrite", "-nobrowse", "-mountpoint", mountPoint, imagePath]
    }

    /// Parses the `/dev/diskN` device node emitted on stdout by `hdiutil attach` (invoked with `mergeStderr: false`).
    public static func parseAttachedDeviceNode(from stdout: String) -> String? {
        for rawLine in stdout.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace)
            if let first = tokens.first, first.hasPrefix("/dev/disk") {
                return String(first)
            }
        }
        return nil
    }

    /// Validates that `sourceURL` contains or IS the required optical disc root folder (`BDMV` or `VIDEO_TS`)
    /// so mastering never flattens contents onto disc root and burns coasters.
    public static func resolveMasteringLayout(
        sourceURL: URL,
        requiredFolderName: String
    ) throws -> DiscMasteringLayout {
        let fm = FileManager.default
        let standardized = sourceURL.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
            throw DiscMasteringValidationError.sourceNotFound(standardized.path)
        }
        guard isDir.boolValue else {
            throw DiscMasteringValidationError.sourceNotDirectory(standardized.path)
        }

        if standardized.lastPathComponent.caseInsensitiveCompare(requiredFolderName) == .orderedSame {
            return .selectedFolderItself(requiredFolderName: requiredFolderName)
        }

        if let children = try? fm.contentsOfDirectory(atPath: standardized.path) {
            for child in children where child.caseInsensitiveCompare(requiredFolderName) == .orderedSame {
                var childIsDir: ObjCBool = false
                let childURL = standardized.appendingPathComponent(child)
                if fm.fileExists(atPath: childURL.path, isDirectory: &childIsDir), childIsDir.boolValue {
                    return .rootContainsFolder(requiredFolderName: requiredFolderName)
                }
            }
        }

        throw DiscMasteringValidationError.missingRequiredStructure(
            expectedFolder: requiredFolderName,
            selectedPath: standardized.path
        )
    }

    /// Resolves the target copy destination inside `mountPoint` for a validated `DiscMasteringLayout`.
    public static func destinationDirectory(
        in mountPoint: URL,
        for layout: DiscMasteringLayout
    ) -> URL {
        switch layout {
        case .rootContainsFolder:
            return mountPoint
        case let .selectedFolderItself(requiredFolderName):
            return mountPoint.appendingPathComponent(requiredFolderName, isDirectory: true)
        }
    }

    /// Validates that an existing ISO image path exists and is a regular file (not a directory).
    public static func validateISOFile(at sourceURL: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), !isDir.boolValue else {
            throw DiscMasteringValidationError.invalidISOFile(sourceURL.path)
        }
    }

    /// Computes required staging image size in MB (15% + 64 MB overhead for UDF 2.50 metadata duplication).
    public static func recommendedUDF250ImageMB(sourceBytes: UInt64) -> Int {
        let estimated = (Double(sourceBytes) * 1.15) / (1024.0 * 1024.0) + 64.0
        guard estimated.isFinite, estimated < Double(Int.max) else {
            return Int.max
        }
        return max(128, Int(estimated.rounded(.up)))
    }

    /// Checks whether a mastered image fits inside the optical disc's reported free capacity (`freeSpaceMB`).
    /// Returns `true` if `discFreeSpaceMB` is unavailable (`nil`).
    public static func fitsOnDisc(imageBytes: UInt64, discFreeSpaceMB: Int?) -> Bool {
        guard let freeMB = discFreeSpaceMB else { return true }
        guard freeMB > 0 else { return false }
        let (roundedUpBytes, overflow) = imageBytes.addingReportingOverflow(1024 * 1024 - 1)
        let imageMB: UInt64 = overflow ? (imageBytes / (1024 * 1024) + 1) : (roundedUpBytes / (1024 * 1024))
        return imageMB <= UInt64(freeMB)
    }

    /// Checks whether the target volume hosting `directory` has enough free space for staging
    /// (image size + 512 MB safety headroom). Never fails open on error or arithmetic overflow.
    public static func hasSufficientDiskSpace(
        at directory: URL,
        requiredBytes: UInt64,
        safetyMarginBytes: UInt64 = 512 * 1024 * 1024
    ) -> (sufficient: Bool, availableBytes: UInt64?) {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available: UInt64?
        if let important = values?.volumeAvailableCapacityForImportantUsage, important >= 0 {
            available = UInt64(important)
        } else if let basic = values?.volumeAvailableCapacity, basic >= 0 {
            available = UInt64(basic)
        } else {
            available = nil
        }
        guard let available else {
            return (false, nil)
        }
        let (needed, overflow) = requiredBytes.addingReportingOverflow(safetyMarginBytes)
        if overflow {
            return (false, available)
        }
        return (available >= needed, available)
    }

    /// Computes total file size in bytes under `url` recursively (safe to call off `@MainActor`).
    public static func directorySizeBytes(at url: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0 else {
                continue
            }
            let (next, overflow) = total.addingReportingOverflow(UInt64(size))
            total = overflow ? UInt64.max : next
        }
        return total
    }

    /// macOS metadata artifacts that must be stripped recursively before unmounting a staged UDF 2.50 image.
    public static let forbiddenStagingEntries: [String] = [
        ".DS_Store",
        ".Spotlight-V100",
        ".fseventsd",
        ".Trashes"
    ]

    /// Recursively removes `.DS_Store`, `._*` AppleDouble files, `.Spotlight-V100`, `.fseventsd`,
    /// and `.Trashes` throughout a staged UDF 2.50 tree. Returns the number of removed items.
    /// Note: Uses POSIX `opendir`/`readdir`/`unlink` directly because macOS Foundation's
    /// `FileManager` directory enumerators can hide `._*` AppleDouble entries.
    @discardableResult
    public static func stripMetadataArtifacts(in directory: URL) -> Int {
        let fm = FileManager.default
        let forbiddenSet = Set(forbiddenStagingEntries)
        var stack: [URL] = [directory]
        var removedCount = 0

        while let currentDir = stack.popLast() {
            #if canImport(Darwin)
            guard let dir = opendir(currentDir.path) else { continue }
            defer { closedir(dir) }

            while let entry = readdir(dir) {
                let dName = entry.pointee.d_name
                let dNameSize = MemoryLayout.size(ofValue: dName)
                let name = withUnsafePointer(to: dName) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: dNameSize) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }

                let itemURL = currentDir.appendingPathComponent(name)
                let dType = Int32(entry.pointee.d_type)
                let isDirectory: Bool
                if dType == Int32(DT_DIR) {
                    isDirectory = true
                } else if dType == Int32(DT_UNKNOWN) {
                    var st = stat()
                    isDirectory = (lstat(itemURL.path, &st) == 0) && ((st.st_mode & S_IFMT) == S_IFDIR)
                } else {
                    isDirectory = false
                }

                if forbiddenSet.contains(name) || name.hasPrefix("._") {
                    if isDirectory {
                        if (try? fm.removeItem(at: itemURL)) != nil {
                            removedCount += 1
                        }
                    } else if unlink(itemURL.path) == 0 || (try? fm.removeItem(at: itemURL)) != nil {
                        removedCount += 1
                    }
                    continue
                }

                if isDirectory {
                    stack.append(itemURL)
                }
            }
            #else
            guard let entries = try? fm.contentsOfDirectory(atPath: currentDir.path) else {
                continue
            }
            for name in entries {
                let itemURL = currentDir.appendingPathComponent(name)
                if forbiddenSet.contains(name) || name.hasPrefix("._") {
                    if (try? fm.removeItem(at: itemURL)) != nil {
                        removedCount += 1
                    }
                    continue
                }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: itemURL.path, isDirectory: &isDir), isDir.boolValue {
                    let attrs = try? fm.attributesOfItem(atPath: itemURL.path)
                    if (attrs?[.type] as? FileAttributeType) == .typeDirectory {
                        stack.append(itemURL)
                    }
                }
            }
            #endif
        }
        return removedCount
    }
}
