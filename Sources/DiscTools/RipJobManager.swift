import Combine
import DiscCore
import Foundation

/// Transcoding presets using Apple Silicon hardware `VideoToolbox` encoders.
public enum VideoToolboxTranscodePreset: String, Sendable, Codable, Equatable, CaseIterable {
    case archiveHEVC = "HEVC 高画质收藏 (VideoToolbox q=68 · MKV)"
    case ipadHEVC = "HEVC 便携 / iPad (VideoToolbox q=58 · MP4)"
    case compatH264 = "H.264 高兼容 (VideoToolbox q=65 · MKV)"

    public var encoderName: String {
        switch self {
        case .archiveHEVC, .ipadHEVC: return "hevc_videotoolbox"
        case .compatH264: return "h264_videotoolbox"
        }
    }

    public var qualityValue: String {
        switch self {
        case .archiveHEVC: return "68"
        case .ipadHEVC: return "58"
        case .compatH264: return "65"
        }
    }

    public var tagArgs: [String] {
        switch self {
        case .archiveHEVC, .ipadHEVC: return ["-tag:v", "hvc1"]
        case .compatH264: return []
        }
    }

    /// Default output container extension for save dialogs (`mp4` for iPad compatibility, `mkv` for archive).
    public var defaultFileExtension: String {
        switch self {
        case .ipadHEVC: return "mp4"
        case .archiveHEVC, .compatH264: return "mkv"
        }
    }
}

/// Path safety guards preventing in-place source file truncation in `ffmpeg` and `mkvmerge`.
public enum RipPathSafety {
    /// Returns `true` when `lhs` and `rhs` resolve to the same file path (after standardization and symlink resolution).
    public static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        let stdL = lhs.standardizedFileURL
        let stdR = rhs.standardizedFileURL
        if stdL == stdR {
            return true
        }
        return stdL.resolvingSymlinksInPath() == stdR.resolvingSymlinksInPath()
    }
}

/// Pure parser for `makemkvcon -r --progress=-same` progress lines (`PRGV:<cur>,<tot>,<max>`)
/// and MakeMKV-scoped Beta Key expiry messages.
public enum MakeMKVProgressParser {
    public static func parseProgress(line: String) -> (current: Double, total: Double)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("PRGV:") else { return nil }
        let parts = trimmed.dropFirst(5).split(separator: ",").compactMap { Double($0) }
        guard parts.count == 3, parts[2] > 0 else { return nil }
        let cur = min(max(parts[0] / parts[2], 0), 1)
        let tot = min(max(parts[1] / parts[2], 0), 1)
        return (cur, tot)
    }

    /// Detects MakeMKV evaluation / Beta Key expiry strictly from `makemkvcon` robot output.
    /// Never matches unrelated numeric output such as `ffmpeg` `frame=5050`.
    public static func isBetaKeyExpired(line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("MSG:5050") || trimmed.hasPrefix("MSG:5051") {
            return true
        }
        let lower = trimmed.lowercased()
        return lower.contains("evaluation period has expired")
            || lower.contains("shareware functionality has expired")
    }
}

/// Pure parser for `mkvmerge` progress output (`Progress: N%`).
public enum MKVMergeProgressParser {
    /// Parses `Progress: 42%` into a normalized `0.0...1.0` fraction.
    public static func parseProgress(line: String) -> Double? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("progress:") else { return nil }
        let valuePart = trimmed.dropFirst("progress:".count)
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "%", with: "")
        guard let pct = Double(valuePart), pct.isFinite else { return nil }
        return min(max(pct / 100.0, 0.0), 1.0)
    }
}

/// Pure parser for `ffmpeg -progress pipe:1` key=value streams and stderr `Duration:` banners.
public enum FFmpegProgressParser {
    private static let progressKeys: Set<String> = [
        "frame", "fps", "bitrate", "total_size",
        "out_time_us", "out_time_ms", "out_time",
        "dup_frames", "drop_frames", "speed", "progress"
    ]

    /// Returns `true` if `line` is a machine-readable `ffmpeg -progress pipe:1` key=value line
    /// that should be filtered out of the 200-line log buffer.
    public static func isProgressKeyValueLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let eqIndex = trimmed.firstIndex(of: "=") else { return false }
        let key = String(trimmed[..<eqIndex])
        if progressKeys.contains(key) {
            return true
        }
        if key.hasPrefix("stream_") && key.hasSuffix("_q") {
            return true
        }
        return false
    }

    /// Parses elapsed output timestamp in seconds from `out_time_us=<microseconds>` or `out_time=HH:MM:SS.micro`.
    public static func parseOutTimeSeconds(line: String) -> Double? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("out_time_us=") {
            let raw = String(trimmed.dropFirst("out_time_us=".count)).trimmingCharacters(in: .whitespaces)
            guard let micros = Double(raw), micros.isFinite, micros >= 0 else { return nil }
            return micros / 1_000_000.0
        }
        if trimmed.hasPrefix("out_time=") {
            let raw = String(trimmed.dropFirst("out_time=".count)).trimmingCharacters(in: .whitespaces)
            return parseClockDuration(raw)
        }
        return nil
    }

    /// Computes normalized progress (`0.0...1.0`) from `ffmpeg -progress` output given `totalDurationSeconds`.
    public static func parseProgress(line: String, totalDurationSeconds: Double?) -> Double? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "progress=end" {
            return 1.0
        }
        guard let outSeconds = parseOutTimeSeconds(line: trimmed),
              let total = totalDurationSeconds,
              total.isFinite,
              total > 0 else {
            return nil
        }
        return min(max(outSeconds / total, 0.0), 1.0)
    }

    /// Parses total input duration in seconds from `ffmpeg` banner lines (`Duration: 01:42:15.30, ...`).
    public static func parseBannerDurationSeconds(line: String) -> Double? {
        guard let range = line.range(of: "Duration:") else { return nil }
        let after = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
        let token = after.split(separator: ",", maxSplits: 1).first.map(String.init) ?? after
        return parseClockDuration(token)
    }

    private static func parseClockDuration(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]),
              let m = Double(parts[1]),
              let s = Double(parts[2]),
              h.isFinite, m.isFinite, s.isFinite,
              h >= 0, m >= 0, s >= 0 else {
            return nil
        }
        return h * 3600.0 + m * 60.0 + s
    }
}

/// Builds lossless MPLS / BDMV -> MKV remux arguments for `mkvmerge` (preserves chapters, PGS, TrueHD/DTS-HD).
public enum MKVMergeCommandBuilder {
    public static let defaultExecutable = "/opt/homebrew/bin/mkvmerge"

    /// Resolves `mkvmerge` dynamically across `HOMEBREW_PREFIX`, `/opt/homebrew/bin`, and `/usr/local/bin`.
    public static func resolveExecutable(
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) -> String? {
        EnvironmentDoctor.resolveHomebrewPath(
            relativePath: "bin/mkvmerge",
            requireExecutable: true,
            environment: environment
        )
    }

    public static func remuxArguments(
        inputPath: String,
        outputMKVPath: String,
        audioTrackIDs: [Int]? = nil,
        subtitleTrackIDs: [Int]? = nil
    ) -> [String] {
        var args: [String] = ["-o", outputMKVPath]
        if let audio = audioTrackIDs {
            if audio.isEmpty {
                args.append("--no-audio")
            } else {
                args += ["--audio-tracks", audio.map(String.init).joined(separator: ",")]
            }
        }
        if let subs = subtitleTrackIDs {
            if subs.isEmpty {
                args.append("--no-subtitles")
            } else {
                args += ["--subtitle-tracks", subs.map(String.init).joined(separator: ",")]
            }
        }
        args.append(inputPath)
        return args
    }
}

/// Builds Apple Silicon `VideoToolbox` hardware transcoding arguments for `ffmpeg`.
public enum VideoToolboxTranscodeBuilder {
    public static let defaultExecutable = "/opt/homebrew/bin/ffmpeg"

    /// Resolves `ffmpeg` dynamically across `HOMEBREW_PREFIX`, `/opt/homebrew/bin`, and `/usr/local/bin`.
    public static func resolveExecutable(
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) -> String? {
        EnvironmentDoctor.resolveHomebrewPath(
            relativePath: "bin/ffmpeg",
            requireExecutable: true,
            environment: environment
        )
    }

    /// Resolves `ffprobe` dynamically across `HOMEBREW_PREFIX`, `/opt/homebrew/bin`, and `/usr/local/bin`.
    public static func resolveFFprobeExecutable(
        environment: [String: String] = ProcessRunner.environmentSnapshot()
    ) -> String? {
        EnvironmentDoctor.resolveHomebrewPath(
            relativePath: "bin/ffprobe",
            requireExecutable: true,
            environment: environment
        )
    }

    /// Builds `ffmpeg` arguments tailored to the preset and output container.
    /// `.ipadHEVC` (or any `.mp4`/`.m4v` target) maps only primary video + audio streams, drops incompatible
    /// PGS/subtitle streams (`-sn`), transcodes audio to AAC 256k, writes `+faststart`, and tags HEVC as `hvc1`.
    public static func transcodeArguments(
        inputPath: String,
        outputPath: String,
        preset: VideoToolboxTranscodePreset
    ) -> [String] {
        let ext = URL(fileURLWithPath: outputPath).pathExtension.lowercased()
        let isMP4Compatible = (preset == .ipadHEVC) || ext == "mp4" || ext == "m4v"

        if isMP4Compatible {
            var args: [String] = [
                "-y",
                "-i", inputPath,
                "-map", "0:v:0",
                "-map", "0:a?",
                "-sn",
                "-c:v", preset.encoderName,
                "-q:v", preset.qualityValue
            ]
            args += preset.tagArgs
            args += [
                "-c:a", "aac",
                "-b:a", "256k",
                "-movflags", "+faststart",
                "-progress", "pipe:1",
                outputPath
            ]
            return args
        }

        var args: [String] = [
            "-y",
            "-i", inputPath,
            "-map", "0",
            "-c:v", preset.encoderName,
            "-q:v", preset.qualityValue
        ]
        args += preset.tagArgs
        args += [
            "-c:a", "copy",
            "-c:s", "copy",
            "-progress", "pipe:1",
            outputPath
        ]
        return args
    }
}

/// Manages Phase 5 ripping (`makemkvcon`), lossless MKV remuxing (`mkvmerge`), and
/// VideoToolbox transcoding (`ffmpeg`) with exclusive `DriveSessionCoordinator` leases.
@MainActor
public final class RipJobManager: ObservableObject {
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var statusMessage: String = "就绪"
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var logLines: [String] = []
    @Published public private(set) var lastError: String?

    private enum RipJobKind {
        case makeMKV
        case mkvMerge
        case ffmpeg
    }

    private var activeCancellation: ProcessCancellationHandle?
    private var activeLease: DriveLease?
    private var activeJobKind: RipJobKind = .makeMKV
    private var activeJobTitle: String = ""
    private var activeExpectedDurationSeconds: Double?

    public init() {}

    public func cancelCurrentJob() {
        if let handle = activeCancellation {
            handle.cancel()
            appendLog("已请求取消当前任务。")
        }
    }

    /// Runs a full decrypted BDMV backup via `makemkvcon -r --progress=-same --decrypt --minlength=0`.
    public func runDecryptedBackup(
        discIndex: Int,
        driveID: String?,
        outputParentDirectory: URL,
        folderName: String,
        coordinator: DriveSessionCoordinator,
        estimatedSizeBytes: UInt64 = 1024 * 1024 * 1024,
        timeoutSeconds: TimeInterval = 14_400
    ) async {
        guard !isRunning else { return }

        let safeFolder = MakeMKVCommandBuilder.sanitizeBackupFolderName(folderName)
        let parentStd = outputParentDirectory.standardizedFileURL
        let targetDir = parentStd.appendingPathComponent(safeFolder, isDirectory: true).standardizedFileURL
        guard targetDir.deletingLastPathComponent() == parentStd else {
            lastError = "输出目录名包含非法路径字符，已中止备份。"
            return
        }

        // makemkvcon backup requires a non-existent destination directory.
        if FileManager.default.fileExists(atPath: targetDir.path) {
            lastError = "目标备份目录已存在（makemkvcon 要求全新目录）：\(targetDir.path)"
            return
        }

        let spaceCheck = UDFMasteringSpec.hasSufficientDiskSpace(
            at: parentStd,
            requiredBytes: estimatedSizeBytes
        )
        if !spaceCheck.sufficient {
            let reqGB = String(format: "%.1f", Double(estimatedSizeBytes) / 1_073_741_824.0)
            let availGB = spaceCheck.availableBytes.map { String(format: "%.1f", Double($0) / 1_073_741_824.0) } ?? "未知"
            lastError = "目标磁盘剩余空间不足（至少需要约 \(reqGB) GB + 0.5 GB 余量，当前仅剩 \(availGB) GB）。"
            return
        }

        guard let exe = MakeMKVCommandBuilder.resolveExecutable() else {
            lastError = "未找到 makemkvcon，请先将 MakeMKV.app 安装到 /Applications/ 或 ~/Applications/。"
            return
        }

        let args = MakeMKVCommandBuilder.backupArguments(discIndex: discIndex, outputDirectory: targetDir.path)
        await executeManagedProcess(
            executable: exe,
            arguments: args,
            driveID: driveID,
            coordinator: coordinator,
            title: "MakeMKV 整盘解密备份 -> \(safeFolder)",
            jobKind: .makeMKV,
            timeoutSeconds: timeoutSeconds,
            cleanupOnCancelURL: targetDir
        )
    }

    /// Runs lossless MPLS / media remuxing via `mkvmerge`.
    public func runLosslessMKVRemux(
        inputPath: String,
        outputMKVURL: URL,
        audioTrackIDs: [Int]? = nil,
        subtitleTrackIDs: [Int]? = nil,
        coordinator: DriveSessionCoordinator,
        timeoutSeconds: TimeInterval = 7200
    ) async {
        guard !isRunning else { return }

        let inputURL = URL(fileURLWithPath: inputPath)
        if RipPathSafety.isSameFile(inputURL, outputMKVURL) {
            lastError = "输出路径与输入源文件相同，已拒绝覆盖以保护原文件。"
            statusMessage = "路径冲突"
            return
        }

        guard let exe = MKVMergeCommandBuilder.resolveExecutable() else {
            lastError = "未找到 mkvmerge，请先运行 `brew install mkvtoolnix`。"
            return
        }

        let args = MKVMergeCommandBuilder.remuxArguments(
            inputPath: inputPath,
            outputMKVPath: outputMKVURL.path,
            audioTrackIDs: audioTrackIDs,
            subtitleTrackIDs: subtitleTrackIDs
        )
        await executeManagedProcess(
            executable: exe,
            arguments: args,
            driveID: nil,
            coordinator: coordinator,
            title: "mkvmerge 无损封装 -> \(outputMKVURL.lastPathComponent)",
            jobKind: .mkvMerge,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Runs Apple Silicon VideoToolbox hardware transcoding via `ffmpeg`.
    public func runVideoToolboxTranscode(
        inputURL: URL,
        outputURL: URL,
        preset: VideoToolboxTranscodePreset,
        coordinator: DriveSessionCoordinator,
        timeoutSeconds: TimeInterval = 14_400
    ) async {
        guard !isRunning else { return }

        if RipPathSafety.isSameFile(inputURL, outputURL) {
            lastError = "输出路径与输入源文件相同，已拒绝覆盖以保护原文件。"
            statusMessage = "路径冲突"
            return
        }

        guard let exe = VideoToolboxTranscodeBuilder.resolveExecutable() else {
            lastError = "未找到 ffmpeg，请先运行 `brew install ffmpeg`。"
            return
        }

        let probedDuration = await probeDurationSeconds(for: inputURL)
        let args = VideoToolboxTranscodeBuilder.transcodeArguments(
            inputPath: inputURL.path,
            outputPath: outputURL.path,
            preset: preset
        )
        await executeManagedProcess(
            executable: exe,
            arguments: args,
            driveID: nil,
            coordinator: coordinator,
            title: "VideoToolbox 硬件转码 -> \(outputURL.lastPathComponent)",
            jobKind: .ffmpeg,
            expectedDurationSeconds: probedDuration,
            timeoutSeconds: timeoutSeconds
        )
    }

    private func probeDurationSeconds(for inputURL: URL) async -> Double? {
        guard let ffprobe = VideoToolboxTranscodeBuilder.resolveFFprobeExecutable() else {
            return nil
        }
        let result = await ProcessRunner.runCapture(
            executable: ffprobe,
            arguments: [
                "-v", "error",
                "-show_entries", "format=duration",
                "-of", "default=noprint_wrappers=1:nokey=1",
                inputURL.path
            ],
            timeoutSeconds: 5.0,
            mergeStderr: false
        )
        guard result.exitCode == 0 else { return nil }
        let trimmed = result.outputString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let duration = Double(trimmed), duration.isFinite, duration > 0 else {
            return nil
        }
        return duration
    }

    private func executeManagedProcess(
        executable: String,
        arguments: [String],
        driveID: String?,
        coordinator: DriveSessionCoordinator,
        title: String,
        jobKind: RipJobKind,
        expectedDurationSeconds: Double? = nil,
        timeoutSeconds: TimeInterval,
        cleanupOnCancelURL: URL? = nil
    ) async {
        guard !isRunning else { return }

        if let driveID {
            do {
                activeLease = try await coordinator.acquire(driveID: driveID, role: .ripping)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }

        lastError = nil
        progress = 0
        activeJobKind = jobKind
        activeJobTitle = title
        activeExpectedDurationSeconds = expectedDurationSeconds
        logLines = ["==> \(title)"]
        isRunning = true
        statusMessage = title

        let cancellation = ProcessCancellationHandle()
        activeCancellation = cancellation

        let result = await ProcessRunner.runStreaming(
            executable: executable,
            arguments: arguments,
            timeoutSeconds: timeoutSeconds,
            cancellation: cancellation
        ) { [weak self] line in
            Task { @MainActor [weak self] in
                self?.consumeOutputLine(line)
            }
        }

        activeCancellation = nil
        if let lease = activeLease {
            activeLease = nil
            await coordinator.release(lease)
        }

        if cancellation.isCancelled, let cleanupURL = cleanupOnCancelURL {
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: cleanupURL)
            }.value
            appendLog("已清理取消任务的残留目录：\(cleanupURL.lastPathComponent)")
        }

        isRunning = false
        if let launchError = result.launchError {
            lastError = "启动进程失败：\(launchError)"
            statusMessage = "启动失败"
        } else if cancellation.isCancelled {
            statusMessage = "任务已取消"
        } else if result.timedOut {
            lastError = "任务执行超时，已自动终止进程。"
            statusMessage = "任务超时"
        } else if result.exitCode == 0 {
            progress = 1.0
            statusMessage = "完成：\(title)"
            appendLog("✓ 任务完成 (exit 0)")
        } else if lastError == nil {
            lastError = "任务异常退出 (exit \(result.exitCode))，请查看下方日志。"
            statusMessage = "失败 (exit \(result.exitCode))"
        }
    }

    private func consumeOutputLine(_ line: String) {
        switch activeJobKind {
        case .makeMKV:
            if let parsed = MakeMKVProgressParser.parseProgress(line: line) {
                progress = parsed.total
                return
            }
            if MakeMKVProgressParser.isBetaKeyExpired(line: line) {
                lastError = "MakeMKV Beta Key 已过期，请在 MakeMKV 中更新授权。"
            }
            appendLog(line)

        case .mkvMerge:
            if let pct = MKVMergeProgressParser.parseProgress(line: line) {
                progress = pct
                return
            }
            appendLog(line)

        case .ffmpeg:
            if activeExpectedDurationSeconds == nil,
               let bannerDuration = FFmpegProgressParser.parseBannerDurationSeconds(line: line) {
                activeExpectedDurationSeconds = bannerDuration
            }
            if let pct = FFmpegProgressParser.parseProgress(
                line: line,
                totalDurationSeconds: activeExpectedDurationSeconds
            ) {
                progress = pct
            } else if activeExpectedDurationSeconds == nil,
                      let outSec = FFmpegProgressParser.parseOutTimeSeconds(line: line) {
                statusMessage = "\(activeJobTitle) (已处理 \(formatElapsed(outSec)))"
            }
            if FFmpegProgressParser.isProgressKeyValueLine(line) {
                return
            }
            appendLog(line)
        }
    }

    private func formatElapsed(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}
