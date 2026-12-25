import Combine
import DiscCore
import Foundation

/// Transcoding presets using Apple Silicon hardware `VideoToolbox` encoders.
public enum VideoToolboxTranscodePreset: String, Sendable, Codable, Equatable, CaseIterable {
    case archiveHEVC = "HEVC 高画质收藏 (VideoToolbox q=68)"
    case ipadHEVC = "HEVC 便携 / iPad (VideoToolbox q=58)"
    case compatH264 = "H.264 高兼容 (VideoToolbox q=65)"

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
}

/// Pure parser for `makemkvcon -r --progress=-same` progress lines (`PRGV:<cur>,<tot>,<max>`).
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
}

/// Builds lossless MPLS / BDMV -> MKV remux arguments for `mkvmerge` (preserves chapters, PGS, TrueHD/DTS-HD).
public enum MKVMergeCommandBuilder {
    public static let defaultExecutable = "/opt/homebrew/bin/mkvmerge"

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

    public static func transcodeArguments(
        inputPath: String,
        outputPath: String,
        preset: VideoToolboxTranscodePreset
    ) -> [String] {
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

    private var activeProcess: Process?
    private var activeLease: DriveLease?
    private weak var coordinator: DriveSessionCoordinator?

    public init() {}

    public func cancelCurrentJob() {
        if let proc = activeProcess, proc.isRunning {
            proc.terminate()
            appendLog("已请求取消当前任务。")
        }
    }

    /// Runs a full decrypted BDMV backup via `makemkvcon -r --progress=-same --decrypt --minlength=0`.
    public func runDecryptedBackup(
        discIndex: Int,
        driveID: String?,
        outputParentDirectory: URL,
        folderName: String,
        coordinator: DriveSessionCoordinator
    ) async {
        // makemkvcon backup requires a non-existent destination directory.
        let safeFolder = folderName.isEmpty ? "BD_BACKUP_\(Int(Date().timeIntervalSince1970))" : folderName
        let targetDir = outputParentDirectory.appendingPathComponent(safeFolder, isDirectory: true)
        if FileManager.default.fileExists(atPath: targetDir.path) {
            lastError = "目标备份目录已存在（makemkvcon 要求全新目录）：\(targetDir.path)"
            return
        }

        let exe = MakeMKVCommandBuilder.defaultExecutable
        guard FileManager.default.isExecutableFile(atPath: exe) else {
            lastError = "未找到 \(exe)，请先将 MakeMKV.app 安装到 /Applications/。"
            return
        }

        let args = MakeMKVCommandBuilder.backupArguments(discIndex: discIndex, outputDirectory: targetDir.path)
        await executeManagedProcess(
            executable: exe,
            arguments: args,
            driveID: driveID,
            coordinator: coordinator,
            title: "MakeMKV 整盘解密备份 -> \(safeFolder)"
        )
    }

    /// Runs lossless MPLS / media remuxing via `mkvmerge`.
    public func runLosslessMKVRemux(
        inputPath: String,
        outputMKVURL: URL,
        audioTrackIDs: [Int]? = nil,
        subtitleTrackIDs: [Int]? = nil,
        coordinator: DriveSessionCoordinator
    ) async {
        let exe = MKVMergeCommandBuilder.defaultExecutable
        guard FileManager.default.isExecutableFile(atPath: exe) else {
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
            title: "mkvmerge 无损封装 -> \(outputMKVURL.lastPathComponent)"
        )
    }

    /// Runs Apple Silicon VideoToolbox hardware transcoding via `ffmpeg`.
    public func runVideoToolboxTranscode(
        inputURL: URL,
        outputURL: URL,
        preset: VideoToolboxTranscodePreset,
        coordinator: DriveSessionCoordinator
    ) async {
        let exe = VideoToolboxTranscodeBuilder.defaultExecutable
        guard FileManager.default.isExecutableFile(atPath: exe) else {
            lastError = "未找到 ffmpeg，请先运行 `brew install ffmpeg`。"
            return
        }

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
            title: "VideoToolbox 硬件转码 -> \(outputURL.lastPathComponent)"
        )
    }

    private func executeManagedProcess(
        executable: String,
        arguments: [String],
        driveID: String?,
        coordinator: DriveSessionCoordinator,
        title: String
    ) async {
        guard !isRunning else { return }
        self.coordinator = coordinator
        lastError = nil
        progress = 0
        logLines = ["==> \(title)"]

        if let driveID {
            do {
                activeLease = try await coordinator.acquire(driveID: driveID, role: .ripping)
            } catch {
                lastError = error.localizedDescription
                return
            }
        }

        isRunning = true
        statusMessage = title

        let exitCode: Int32 = await Task.detached(priority: .utility) { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            await MainActor.run {
                self?.activeProcess = process
            }

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
                let lines = chunk.components(separatedBy: .newlines).filter { !$0.isEmpty }
                Task { @MainActor [weak self] in
                    for line in lines {
                        self?.consumeOutputLine(line)
                    }
                }
            }

            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                Task { @MainActor [weak self] in
                    self?.lastError = "启动进程失败：\(error.localizedDescription)"
                }
                pipe.fileHandleForReading.readabilityHandler = nil
                return -1
            }

            pipe.fileHandleForReading.readabilityHandler = nil
            return process.terminationStatus
        }.value

        activeProcess = nil
        if let lease = activeLease {
            await coordinator.release(lease)
            activeLease = nil
        }

        isRunning = false
        if exitCode == 0 {
            progress = 1.0
            statusMessage = "完成：\(title)"
            appendLog("✓ 任务完成 (exit 0)")
        } else if lastError == nil {
            lastError = "任务异常退出 (exit \(exitCode))，请查看下方日志。"
            statusMessage = "失败 (exit \(exitCode))"
        }
    }

    private func consumeOutputLine(_ line: String) {
        if let parsed = MakeMKVProgressParser.parseProgress(line: line) {
            progress = parsed.total
            return
        }
        if line.contains("5050") || line.lowercased().contains("evaluation period has expired") {
            lastError = "MakeMKV Beta Key 已过期，请在 MakeMKV 中更新授权。"
        }
        appendLog(line)
    }

    private func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}
