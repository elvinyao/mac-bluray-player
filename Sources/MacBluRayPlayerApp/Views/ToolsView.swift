import AppKit
import DiscCore
import DiscTools
import SwiftUI

/// Phase 5 Ripping, VideoToolbox Transcoding & Two-Stage UDF 2.50/1.02 Disc Burning Workbench.
/// Observes hoisted `RipJobManager`, `BurnJobManager`, and workbench selections owned by `AppViewModel`
/// so switching sidebar views never destroys running jobs or resets selections.
struct ToolsView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var ripManager: RipJobManager
    @ObservedObject var burnManager: BurnJobManager

    @State private var pendingAction: PendingOpticalAction?

    private enum PendingOpticalAction {
        case burn(
            drive: OpticalDrive,
            driveSelector: String,
            mediaTypeDescription: String,
            sourceURL: URL,
            sourceKind: BurnSourceKind,
            volumeName: String,
            verify: Bool
        )
        case erase(
            drive: OpticalDrive,
            driveSelector: String,
            mediaTypeDescription: String,
            mode: DiscEraseMode
        )

        var alertTitle: String {
            switch self {
            case .burn: return "确认物理刻录光盘？"
            case .erase: return "确认擦除可擦写光盘？"
            }
        }
    }

    private var resolvedTargetDrive: OpticalDrive? {
        if let match = viewModel.driveMonitor.drives.first(where: { $0.id == viewModel.toolsSelectedDriveID }) {
            return match
        }
        return viewModel.driveMonitor.drives.first
    }

    private var resolvedDriveSelector: String? {
        guard let target = resolvedTargetDrive else { return nil }
        return DRUtilCommandBuilder.driveSelector(for: target, in: viewModel.driveMonitor.drives)
    }

    private func resolvedMediaDescription(for drive: OpticalDrive) -> String {
        if let media = burnManager.mediaStatus, !media.mediaType.isEmpty, media.mediaType != "Unknown" {
            let blankNote = media.isBlank ? "空白盘" : (media.isErasable ? "可擦写" : "非空白")
            let spaceNote = media.freeSpaceMB.map { " · \($0) MB" } ?? ""
            return "\(media.mediaType) (\(blankNote)\(spaceNote))"
        }
        return drive.mediaType.rawValue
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
                Picker("", selection: $viewModel.toolsSelectedTab) {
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
                    Picker("目标物理光驱", selection: $viewModel.toolsSelectedDriveID) {
                        ForEach(viewModel.driveMonitor.drives) { drive in
                            Text("\(drive.displayTitle) (\(drive.bsdName))").tag(drive.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)
                    Spacer()
                }
            } else {
                Label("未检测到已连接的物理光驱：光盘刻录与擦除操作已安全禁用。", systemImage: "opticaldisc")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if viewModel.toolsSelectedTab == 0 {
                ripWorkbench
            } else {
                burnWorkbench
            }
        }
        .padding(20)
        .onAppear {
            viewModel.syncToolsDriveSelection(for: viewModel.driveMonitor.drives)
        }
        .onChange(of: viewModel.driveMonitor.drives) { _, drives in
            viewModel.syncToolsDriveSelection(for: drives)
        }
        .onChange(of: viewModel.toolsSelectedDriveID) { _, newDriveID in
            viewModel.syncToolsRipIndex(forDriveID: newDriveID)
        }
        .onChange(of: viewModel.toolsRipDiscIndex) { _, newIndex in
            viewModel.syncToolsDriveID(forRipDiscIndex: newIndex)
        }
        .onChange(of: viewModel.toolsBurnSourceKind) { _, _ in
            viewModel.toolsBurnSourceURL = nil
        }
        .alert(
            pendingAction?.alertTitle ?? "",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            presenting: pendingAction
        ) { action in
            Button("取消", role: .cancel) {
                pendingAction = nil
            }
            switch action {
            case let .burn(drive, selector, _, sourceURL, sourceKind, volumeName, verify):
                Button("确认开始刻录", role: .destructive) {
                    pendingAction = nil
                    Task {
                        await viewModel.stopPlaybackAndReleaseLease()
                        await burnManager.runBurn(
                            sourceURL: sourceURL,
                            sourceKind: sourceKind,
                            volumeName: volumeName,
                            speed: nil,
                            verify: verify,
                            driveID: drive.id,
                            coordinator: viewModel.sessionCoordinator,
                            driveSelector: selector,
                            beforeDeviceWrite: {
                                try? await viewModel.driveMonitor.unmount(bsdName: drive.bsdName)
                            }
                        )
                    }
                }
            case let .erase(drive, selector, _, mode):
                Button("永久擦除 (\(mode.rawValue))", role: .destructive) {
                    pendingAction = nil
                    Task {
                        await viewModel.stopPlaybackAndReleaseLease()
                        await burnManager.runErase(
                            mode: mode,
                            driveID: drive.id,
                            coordinator: viewModel.sessionCoordinator,
                            driveSelector: selector,
                            beforeDeviceWrite: {
                                try? await viewModel.driveMonitor.unmount(bsdName: drive.bsdName)
                            }
                        )
                    }
                }
            }
        } message: { action in
            switch action {
            case let .burn(drive, _, mediaDesc, sourceURL, sourceKind, volumeName, verify):
                Text(
                    "目标光驱：\(drive.displayTitle) (\(drive.bsdName))\n"
                    + "光盘介质：\(mediaDesc)\n"
                    + "刻录模式：\(sourceKind.rawValue)\n"
                    + "刻录源：\(sourceURL.lastPathComponent)（卷标：\(volumeName)，校验：\(verify ? "开启" : "关闭")）\n\n"
                    + "确认后将写入物理光盘，一次性光盘（BD-R / DVD-R）写入后不可逆。"
                )
            case let .erase(drive, _, mediaDesc, mode):
                Text(
                    "目标光驱：\(drive.displayTitle) (\(drive.bsdName))\n"
                    + "光盘介质：\(mediaDesc)\n"
                    + "擦除方式：\(mode.rawValue)\n\n"
                    + "盘片上所有数据将被永久清除且不可恢复。"
                )
            }
        }
    }

    private var ripWorkbench: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("1. 商业盘整盘解密备份 (makemkvcon --minlength=0)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Stepper("MakeMKV 光驱编号 (disc:\(viewModel.toolsRipDiscIndex))", value: $viewModel.toolsRipDiscIndex, in: 0...7)
                            Spacer()
                            TextField("输出目录名", text: $viewModel.toolsBackupFolderName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 200)
                        }
                        HStack {
                            Text("自动传 --minlength=0 保护日版动画 90 秒 NCOP/NCED，目标目录自动新建并与上方所选光驱租约联动。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("选择保存位置并开始备份…") {
                                let targetDrive = resolvedTargetDrive
                                let discIndex = viewModel.toolsRipDiscIndex
                                let folderName = viewModel.toolsBackupFolderName
                                Task {
                                    guard let parent = await pickDirectory(title: "选择整盘备份父目录") else { return }
                                    await viewModel.stopPlaybackAndReleaseLease()
                                    let estimatedBytes = estimatedDiscBytes(for: targetDrive)
                                    await ripManager.runDecryptedBackup(
                                        discIndex: discIndex,
                                        driveID: targetDrive?.id,
                                        outputParentDirectory: parent,
                                        folderName: folderName,
                                        coordinator: viewModel.sessionCoordinator,
                                        estimatedSizeBytes: estimatedBytes
                                    )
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
                            Text(viewModel.toolsRemuxInputURL?.path ?? "选择已解密 BDMV/PLAYLIST/00001.mpls 或媒体文件")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("完整保留章节、PGS 图形字幕、TrueHD / DTS-HD MA 次时代音轨与语言标签。")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("选择输入…") {
                            Task {
                                if let url = await pickFile(title: "选择 MPLS 播放列表或媒体文件") {
                                    viewModel.toolsRemuxInputURL = url
                                }
                            }
                        }
                        Button("无损输出 MKV…") {
                            guard let input = viewModel.toolsRemuxInputURL else { return }
                            Task {
                                guard let outURL = await pickSaveFile(defaultName: "output.mkv") else { return }
                                await ripManager.runLosslessMKVRemux(
                                    inputPath: input.path,
                                    outputMKVURL: outURL,
                                    coordinator: viewModel.sessionCoordinator
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(ripManager.isRunning || viewModel.toolsRemuxInputURL == nil)
                    }
                    .padding(8)
                }

                GroupBox("3. Apple Silicon VideoToolbox 硬件转码 (ffmpeg)") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("转码预设", selection: $viewModel.toolsTranscodePreset) {
                            ForEach(VideoToolboxTranscodePreset.allCases, id: \.self) { preset in
                                Text(preset.rawValue).tag(preset)
                            }
                        }
                        HStack {
                            Text(viewModel.toolsTranscodeInputURL?.lastPathComponent ?? "未选择输入 MKV / MP4")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("选择视频…") {
                                Task {
                                    if let url = await pickFile(title: "选择要转码的视频文件") {
                                        viewModel.toolsTranscodeInputURL = url
                                    }
                                }
                            }
                            Button("开始硬解转码…") {
                                guard let input = viewModel.toolsTranscodeInputURL else { return }
                                let preset = viewModel.toolsTranscodePreset
                                let defaultName = "transcoded.\(preset.defaultFileExtension)"
                                Task {
                                    guard let outURL = await pickSaveFile(defaultName: defaultName) else { return }
                                    await ripManager.runVideoToolboxTranscode(
                                        inputURL: input,
                                        outputURL: outURL,
                                        preset: preset,
                                        coordinator: viewModel.sessionCoordinator
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(ripManager.isRunning || viewModel.toolsTranscodeInputURL == nil)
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
                            let selector = resolvedDriveSelector
                            Task {
                                _ = await burnManager.refreshMediaStatus(driveSelector: selector)
                            }
                        }
                        .disabled(burnManager.isRunning || resolvedTargetDrive == nil || resolvedDriveSelector == nil)
                    }
                    .padding(8)
                }

                GroupBox("两阶段制盘 → 刻录（UDF 2.50 / UDF 1.02 / ISO）") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("刻录模式", selection: $viewModel.toolsBurnSourceKind) {
                            ForEach(BurnSourceKind.allCases, id: \.self) { kind in
                                Text(kind.rawValue).tag(kind)
                            }
                        }

                        HStack {
                            TextField("光盘卷标", text: $viewModel.toolsBurnVolumeName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 200)
                            Toggle("刻录后自动校验 (-verify)", isOn: $viewModel.toolsBurnVerify)
                            Spacer()
                        }

                        HStack {
                            Text(viewModel.toolsBurnSourceURL?.path ?? "请选择要刻录的 BDMV 文件夹、VIDEO_TS 文件夹或 .iso 文件")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Button("选择源…") {
                                let kind = viewModel.toolsBurnSourceKind
                                Task {
                                    let picked: URL?
                                    if kind == .existingISO {
                                        picked = await pickFile(title: "选择 .iso 光盘镜像")
                                    } else {
                                        picked = await pickDirectory(title: "选择 BDMV / VIDEO_TS 源文件夹")
                                    }
                                    if let picked {
                                        viewModel.toolsBurnSourceURL = picked
                                    }
                                }
                            }
                            Button("开始刻录…") {
                                guard let src = viewModel.toolsBurnSourceURL,
                                      let targetDrive = resolvedTargetDrive,
                                      let selector = resolvedDriveSelector else {
                                    return
                                }
                                pendingAction = .burn(
                                    drive: targetDrive,
                                    driveSelector: selector,
                                    mediaTypeDescription: resolvedMediaDescription(for: targetDrive),
                                    sourceURL: src,
                                    sourceKind: viewModel.toolsBurnSourceKind,
                                    volumeName: viewModel.toolsBurnVolumeName,
                                    verify: viewModel.toolsBurnVerify
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(
                                burnManager.isRunning
                                    || viewModel.toolsBurnSourceURL == nil
                                    || resolvedTargetDrive == nil
                                    || resolvedDriveSelector == nil
                            )
                        }
                    }
                    .padding(8)
                }

                GroupBox("可擦写光盘擦除 (BD-RE / DVD-RW)") {
                    HStack {
                        Picker("擦除方式", selection: $viewModel.toolsEraseMode) {
                            ForEach(DiscEraseMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .frame(width: 280)
                        Spacer()
                        Button("擦除光盘…", role: .destructive) {
                            guard let targetDrive = resolvedTargetDrive,
                                  let selector = resolvedDriveSelector else {
                                return
                            }
                            pendingAction = .erase(
                                drive: targetDrive,
                                driveSelector: selector,
                                mediaTypeDescription: resolvedMediaDescription(for: targetDrive),
                                mode: viewModel.toolsEraseMode
                            )
                        }
                        .buttonStyle(.bordered)
                        .disabled(
                            burnManager.isRunning
                                || resolvedTargetDrive == nil
                                || resolvedDriveSelector == nil
                        )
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

    private func estimatedDiscBytes(for drive: OpticalDrive?) -> UInt64 {
        if let mountPath = drive?.mountPath {
            let mountURL = URL(fileURLWithPath: mountPath, isDirectory: true)
            if let total = try? mountURL.resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity,
               total > 0 {
                return UInt64(total)
            }
        }
        return 1024 * 1024 * 1024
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

    private func pickDirectory(title: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return await viewModel.presentOpenPanel(panel)
    }

    private func pickFile(title: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return await viewModel.presentOpenPanel(panel)
    }

    private func pickSaveFile(defaultName: String) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        return await viewModel.presentSavePanel(panel)
    }
}
