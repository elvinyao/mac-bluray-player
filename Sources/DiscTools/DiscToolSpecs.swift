import DiscCore
import Foundation

/// Builds verified `makemkvcon` CLI arguments for Phase 5 ripping and decryption backups.
public enum MakeMKVCommandBuilder {
    public static let defaultExecutable = "/Applications/MakeMKV.app/Contents/MacOS/makemkvcon"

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

    /// Arguments for `hdiutil create` to allocate a writable raw image (`UDRW`) ready for `/sbin/newfs_udf -r 2.50`.
    /// Using `-type UDRW` + `hdiutil attach -nomount -readwrite` ensures the block device is writable
    /// (unlike `-type UDTO`, which attaches read-only by default and causes `newfs_udf` to fail).
    public static func bluRayWritableImageCreateArguments(
        sizeMB: Int,
        outputImagePath: String
    ) -> [String] {
        [
            "create",
            "-size", "\(max(128, sizeMB))m",
            "-fs", "NONE",
            "-layout", "NONE",
            "-type", "UDRW",
            "-ov",
            "-o", outputImagePath
        ]
    }

    /// Computes required staging image size in MB (15% + 64 MB overhead for UDF 2.50 metadata duplication).
    public static func recommendedUDF250ImageMB(sourceBytes: UInt64) -> Int {
        max(128, Int((Double(sourceBytes) * 1.15) / (1024.0 * 1024.0)) + 64)
    }

    /// Checks whether the target volume hosting `directory` has enough free space for staging
    /// (image size + 512 MB safety headroom).
    public static func hasSufficientDiskSpace(
        at directory: URL,
        requiredBytes: UInt64,
        safetyMarginBytes: UInt64 = 512 * 1024 * 1024
    ) -> (sufficient: Bool, availableBytes: UInt64?) {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available: UInt64?
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            available = UInt64(important)
        } else if let basic = values?.volumeAvailableCapacity, basic > 0 {
            available = UInt64(basic)
        } else {
            available = nil
        }
        guard let available else {
            return (true, nil)
        }
        let needed = requiredBytes &+ safetyMarginBytes
        return (available >= needed, available)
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
    @discardableResult
    public static func stripMetadataArtifacts(in directory: URL) -> Int {
        let fm = FileManager.default
        let forbiddenSet = Set(forbiddenStagingEntries)
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return 0
        }

        var targets: [URL] = []
        for case let itemURL as URL in enumerator {
            let name = itemURL.lastPathComponent
            if forbiddenSet.contains(name) || name.hasPrefix("._") {
                targets.append(itemURL)
                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    enumerator.skipDescendants()
                }
            }
        }

        // Remove deepest paths first so parent directories never interfere with children.
        var removedCount = 0
        for target in targets.sorted(by: { $0.path.count > $1.path.count }) {
            if (try? fm.removeItem(at: target)) != nil {
                removedCount += 1
            }
        }
        return removedCount
    }
}
