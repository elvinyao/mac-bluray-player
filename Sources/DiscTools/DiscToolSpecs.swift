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

    /// macOS metadata artifacts that must be stripped before unmounting a staged UDF 2.50 image.
    public static let forbiddenStagingEntries: [String] = [
        ".DS_Store",
        ".Spotlight-V100",
        ".fseventsd",
        ".Trashes"
    ]
}
