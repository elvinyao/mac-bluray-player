import AppKit
import DiscCore
import DiscTools
import SwiftUI

/// Phase 5 Ripping, VideoToolbox Transcoding & Two-Stage UDF 2.50/1.02 Disc Burning Workbench.
/// Observes hoisted `RipJobManager` and `BurnJobManager` owned by `AppViewModel` so switching
/// sidebar views never destroys running jobs or orphans child processes.
struct ToolsView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var ripManager: RipJobManager
    @ObservedObject var burnManager: BurnJobManager

    @State private var selectedTab: Int = 0
    @State private var selectedDriveID: String = ""

    // Ripping state
    @State private var ripDiscIndex: Int = 0
    @State private var backupFolderName: String = "JP_BD_BACKUP"
    @State private var remuxInputURL: URL?
    @State private var transcodeInputURL: URL?
    @State private var transcodePreset: VideoToolboxTranscodePreset = .archiveHEVC

    // Burning state
    @State private var burnSourceKind: BurnSourceKind = .bdmvUDF250
    @State private var burnSourceURL: URL?
    @State private var burnVolumeName: String = "BD_ARCHIVE"
    @State private var burnVerify: Bool = true
    @State private var eraseMode: DiscEraseMode = .quick
    @State private var showEraseConfirmation: Bool = false

    private var resolvedTargetDrive: OpticalDrive? {
        if let match = viewModel.driveMonitor.drives.first(where: { $0.id == selectedDriveID }) {
            return match
        }
        return viewModel.driveMonitor.drives.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("翻录与刻录工作台 (Phase 5)")
                        .font(.title2.bold())
                    Text("受 DriveSessionCoordinator 独占租约保护：先等待释放播放租约并安全卸载光驱")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("", selection: $selectedTab) {
                    Text("翻录与转码 (Rip & Transcode)").tag(0)
                    Text("光盘刻录与擦除 (Burn & Erase)").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 360)
            }

            if !viewModel.driveMonitor.drives.isEmpty {
                HStack(spacing: 10) {
                    Text("目标物理光驱：")
                        .font(.subheadline.bold())
                    Picker("目标物理光驱", selection: $selectedDriveID) {
                        ForEach(viewModel.driveMonitor.drives) { drive in
                            Text("\(drive.displayTitle) (\(drive.bsdName))").tag(drive.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)
                    Spacer()
                }
            }

            if selectedTab == 0 {
                ripWorkbench
            } else {
                burnWorkbench
            }
        }
        .padding(20)
        .onAppear {
            if selectedDriveID.isEmpty, let first = viewModel.driveMonitor.drives.first {
                selectedDriveID = first.id
            }
        }
        .alert("确认擦除可擦写光盘？", isPresented: $showEraseConfirmation) {
            Button("取消", role: .cancel) {}
            Button("永久擦除 (\(eraseMode.rawValue))", role: .destructive) {
                let targetDrive = resolvedTargetDrive
                Task {
                    await viewModel.stopPlaybackAndReleaseLease()
                    await burnManager.runErase(
                        mode: eraseMode,
                        driveID: targetDrive?.id,
                        coordinator: viewModel.sessionCoordinator,
                        driveSelector: targetDrive?.bsdName,
                        beforeDeviceWrite: {
                            if let bsd = targetDrive?.bsdName {
                                try? await viewModel.driveMonitor.unmount(bsdName: bsd)
                            }
                        }
                    )
                }
            }
        } message: {
            let targetLabel = resolvedTargetDrive.map { "\($0.displayTitle) (\($0.bsdName))" }
                ?? burnManager.mediaStatus?.driveName
                ?? "当前光驱"
            Text("即将对「\(targetLabel)」中的光盘执行\(eraseMode.rawValue)，盘片上所有数据将被永久清除且不可恢复。")
        }
    }

    private var ripWorkbench: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("1. 商业盘整盘解密备份 (makemkvcon --minlength=0)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Stepper("MakeMKV 光驱编号 (disc:\(ripDiscIndex))", value: $ripDiscIndex, in: 0...7)
                            Spacer()
                            TextField("输出目录名", text: $backupFolderName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 200)
                        }
                        HStack {
                            Text("自动传 --minlength=0 保护日版动画 90 秒 NCOP/NCED，目标目录自动新建。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("选择保存位置并开始备份…") {
                                if let parent = pickDirectory(title: "选择整盘备份父目录") {
                                    let driveID = resolvedTargetDrive?.id
                                    Task {
                                        await viewModel.stopPlaybackAndReleaseLease()
                                        await ripManager.runDecryptedBackup(
                                            discIndex: ripDiscIndex,
                                            driveID: driveID,
                                            outputParentDirectory: parent,
                                            folderName: backupFolderName,
                                            coordinator: viewModel.sessionCoordinator
                                        )
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(ripManager.isRunning)
                        }
                    }
                    .padding(8)
                }

                GroupBox("2. 无损 MPLS → MKV 封装 (mkvmerge)") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(remuxInputURL?.path ?? "选择已解密 BDMV/PLAYLIST/00001.mpls 或媒体文件")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("完整保留章节、PGS 图形字幕、TrueHD / DTS-HD MA 次时代音轨与语言标签。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("选择输入…") {
                            remuxInputURL = pickFile(title: "选择 MPLS 播放列表或媒体文件")
                        }
                        Button("无损输出 MKV…") {
                            guard let input = remuxInputURL,
                                  let outURL = pickSaveFile(defaultName: "output.mkv") else { return }
                            Task {
                                await ripManager.runLosslessMKVRemux(
                                    inputPath: input.path,
                                    outputMKVURL: outURL,
                                    coordinator: viewModel.sessionCoordinator
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(ripManager.isRunning || remuxInputURL == nil)
                    }
                    .padding(8)
                }

                GroupBox("3. Apple Silicon VideoToolbox 硬件转码 (ffmpeg)") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("转码预设", selection: $transcodePreset) {
                            ForEach(VideoToolboxTranscodePreset.allCases, id: \.self) { preset in
                                Text(preset.rawValue).tag(preset)
                            }
                        }
                        HStack {
                            Text(transcodeInputURL?.lastPathComponent ?? "未选择输入 MKV / MP4")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("选择视频…") {
                                transcodeInputURL = pickFile(title: "选择要转码的视频文件")
                            }
                            Button("开始硬解转码…") {
                                guard let input = transcodeInputURL,
                                      let outURL = pickSaveFile(defaultName: "transcoded.mkv") else { return }
                                Task {
                                    await ripManager.runVideoToolboxTranscode(
                                        inputURL: input,
                                        outputURL: outURL,
                                        preset: transcodePreset,
                                        coordinator: viewModel.sessionCoordinator
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(ripManager.isRunning || transcodeInputURL == nil)
                        }
                    }
                    .padding(8)
                }

                jobStatusBox(
                    status: ripManager.statusMessage,
                    progress: ripManager.progress,
                    isRunning: ripManager.isRunning,
                    error: ripManager.lastError,
                    logs: ripManager.logLines,
                    onCancel: { ripManager.cancelCurrentJob() }
                )
            }
        }
    }

    private var burnWorkbench: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("光驱空白盘状态 (drutil status)") {
                    HStack {
                        if let media = burnManager.mediaStatus {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(media.driveName) · \(media.mediaType)")
                                    .font(.headline)
                                Text("空白盘: \(media.isBlank ? "是" : "否") · 可擦写: \(media.isErasable ? "是" : "否")" + (media.freeSpaceMB.map { " · 可用容量: \($0) MB" } ?? ""))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Text("点击右侧按钮读取刻录机介质信息")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("读取介质状态") {
                            let selector = resolvedTargetDrive?.bsdName
                            Task { await burnManager.refreshMediaStatus(driveSelector: selector) }
                        }
                    }
                    .padding(8)
                }

                GroupBox("两阶段制盘 → 刻录（UDF 2.50 / UDF 1.02 / ISO）") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("刻录模式", selection: $burnSourceKind) {
                            ForEach(BurnSourceKind.allCases, id: \.self) { kind in
                                Text(kind.rawValue).tag(kind)
                            }
                        }

                        HStack {
                            TextField("光盘卷标", text: $burnVolumeName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 200)
                            Toggle("刻录后自动校验 (-verify)", isOn: $burnVerify)
                            Spacer()
                        }

                        HStack {
                            Text(burnSourceURL?.path ?? "请选择要刻录的 BDMV 文件夹、VIDEO_TS 文件夹或 .iso 文件")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button("选择源…") {
                                burnSourceURL = burnSourceKind == .existingISO
                                    ? pickFile(title: "选择 .iso 光盘镜像")
                                    : pickDirectory(title: "选择 BDMV / VIDEO_TS 源文件夹")
                            }
                            Button("开始刻录") {
                                guard let src = burnSourceURL else { return }
                                let targetDrive = resolvedTargetDrive
                                Task {
                                    await viewModel.stopPlaybackAndReleaseLease()
                                    await burnManager.runBurn(
                                        sourceURL: src,
                                        sourceKind: burnSourceKind,
                                        volumeName: burnVolumeName,
                                        speed: nil,
                                        verify: burnVerify,
                                        driveID: targetDrive?.id,
                                        coordinator: viewModel.sessionCoordinator,
                                        driveSelector: targetDrive?.bsdName,
                                        beforeDeviceWrite: {
                                            if let bsd = targetDrive?.bsdName {
                                                try? await viewModel.driveMonitor.unmount(bsdName: bsd)
                                            }
                                        }
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(burnManager.isRunning || burnSourceURL == nil)
                        }
                    }
                    .padding(8)
                }

                GroupBox("可擦写光盘擦除 (BD-RE / DVD-RW)") {
                    HStack {
                        Picker("擦除方式", selection: $eraseMode) {
                            ForEach(DiscEraseMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .frame(width: 280)
                        Spacer()
                        Button("擦除光盘…", role: .destructive) {
                            showEraseConfirmation = true
                        }
                        .buttonStyle(.bordered)
                        .disabled(burnManager.isRunning)
                    }
                    .padding(8)
                }

                jobStatusBox(
                    status: burnManager.statusMessage,
                    progress: nil,
                    isRunning: burnManager.isRunning,
                    error: burnManager.lastError,
                    logs: burnManager.logLines,
                    onCancel: { burnManager.cancelCurrentJob() }
                )
            }
        }
    }

    private func jobStatusBox(
        status: String,
        progress: Double?,
        isRunning: Bool,
        error: String?,
        logs: [String],
        onCancel: @escaping () -> Void
    ) -> some View {
        GroupBox("任务状态与实时日志") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(status).font(.headline)
                    Spacer()
                    if isRunning {
                        Button("取消任务", role: .destructive, action: onCancel)
                            .controlSize(.small)
                    }
                }
                if let progress, isRunning || progress > 0 {
                    ProgressView(value: progress)
                }
                if let error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: 140)
                .padding(6)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(6)
        }
    }

    private func pickDirectory(title: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func pickFile(title: String) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func pickSaveFile(defaultName: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        return panel.runModal() == .OK ? panel.url : nil
    }
}
