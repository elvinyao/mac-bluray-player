import DiscCore
import Foundation
import PlayerEngine
import SwiftUI

/// Native player view embedding `MPVVideoView` with auto-hiding HUD, Phase 3 Stats OSD & Always-on-Top,
/// Phase 4 unified `libmpv 0.42+` BD-J/HDMV Menu Mode D-Pad + keyboard `discnav` + 1-click Title Mode fallback,
/// and Chinese troubleshooting error overlay.
struct PlayerView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var engine: MPVEngine

    @FocusState private var isPlayerFocused: Bool
    @State private var showTrackPopover = false
    @State private var showPlaylistDrawer = false
    @State private var showMenuRemote = false
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0
    @State private var volumeDraft: Double?
    @State private var lastVolumeDispatchUptime: TimeInterval = 0

    @State private var isHUDVisible = true
    @State private var isHoveringHUD = false
    @State private var hudHideTask: Task<Void, Never>?
    @State private var lastHoverLocation: CGPoint?

    private var shouldShowHUD: Bool {
        isHUDVisible
            || isHoveringHUD
            || isScrubbing
            || showTrackPopover
            || engine.lastError != nil
            || (engine.isPaused && !engine.isDiscMenuActive)
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black

                MPVVideoView(engine: engine) { subtitleURL in
                    engine.addExternalSubtitle(url: subtitleURL)
                }

                if engine.showStatsOverlay {
                    VStack {
                        HStack {
                            statsOSDCard
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.top, 78)
                    .padding(.leading, 16)
                    .allowsHitTesting(false)
                }

                if engine.isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.large)
                        Text("正在加载流媒体 / 解密中…")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                    }
                    .padding(16)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
                    .allowsHitTesting(false)
                }

                if let error = engine.lastError {
                    let advice = DecryptionErrorAdvisor.advise(
                        rawError: error,
                        isUHD: viewModel.currentInspection?.mediaType == .uhdBluRay
                    )
                    VStack(alignment: .leading, spacing: 8) {
                        Label(advice?.title ?? "播放出错", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(.orange)
                        Text(advice?.cause ?? error)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        if let steps = advice?.steps {
                            ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                                Text("\(idx + 1). \(step)")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.9))
                            }
                        }
                        HStack {
                            Text("原始错误：\(error)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.6))
                            Spacer()
                            Button("打开 Environment Doctor") {
                                viewModel.stopPlayback()
                                viewModel.selectedDestination = .doctor
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: 520)
                    .padding(16)
                    .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                }

                VStack(spacing: 10) {
                    topHUD
                        .opacity(shouldShowHUD ? 1 : 0)
                        .allowsHitTesting(shouldShowHUD)
                        .onHover { hovering in
                            handleHUDHoverChange(hovering)
                        }

                    if engine.menuExternalSubtitleWarning {
                        menuSubtitleWarningBanner
                    }

                    Spacer()

                    if engine.mode == .menu && (showMenuRemote || (engine.isDiscMenuActive && shouldShowHUD)) {
                        HStack {
                            Spacer()
                            bdMenuRemotePad
                                .onHover { hovering in
                                    handleHUDHoverChange(hovering)
                                }
                        }
                    }

                    bottomHUD
                        .opacity(shouldShowHUD ? 1 : 0)
                        .allowsHitTesting(shouldShowHUD)
                        .onHover { hovering in
                            handleHUDHoverChange(hovering)
                        }
                }
                .padding(16)
                .animation(.easeInOut(duration: 0.2), value: shouldShowHUD)
            }
            .onContinuousHover { phase in
                switch phase {
                case let .active(location):
                    let movedSignificantly: Bool
                    if let prev = lastHoverLocation {
                        let dx = location.x - prev.x
                        let dy = location.y - prev.y
                        movedSignificantly = (dx * dx + dy * dy) >= 4.0
                    } else {
                        movedSignificantly = true
                    }
                    if movedSignificantly {
                        lastHoverLocation = location
                        revealHUDAndScheduleAutoHide()
                    }
                case .ended:
                    lastHoverLocation = nil
                    if !isHoveringHUD {
                        scheduleHUDAutoHide(delaySeconds: 1.5)
                    }
                }
            }

            if showPlaylistDrawer {
                Divider()
                playlistAndChapterDrawer
                    .frame(width: 280)
                    .background(.regularMaterial)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isPlayerFocused)
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, .return]) { press in
            if engine.isDiscMenuActive {
                switch press.key {
                case .upArrow:
                    engine.sendDiscNav(.up)
                    return .handled
                case .downArrow:
                    engine.sendDiscNav(.down)
                    return .handled
                case .leftArrow:
                    engine.sendDiscNav(.left)
                    return .handled
                case .rightArrow:
                    engine.sendDiscNav(.right)
                    return .handled
                case .return:
                    engine.sendDiscNav(.select)
                    return .handled
                default:
                    return .ignored
                }
            }

            switch press.key {
            case .leftArrow:
                engine.seekRelative(-10)
                revealHUDAndScheduleAutoHide()
                return .handled
            case .rightArrow:
                engine.seekRelative(10)
                revealHUDAndScheduleAutoHide()
                return .handled
            default:
                return .ignored
            }
        }
        .onAppear {
            isPlayerFocused = true
            revealHUDAndScheduleAutoHide()
        }
        .onChange(of: engine.isDiscMenuActive) { _, active in
            if active {
                isPlayerFocused = true
                scheduleHUDAutoHide(delaySeconds: 2.0)
            }
        }
        .onChange(of: showTrackPopover) { _, open in
            if open {
                hudHideTask?.cancel()
            } else {
                scheduleHUDAutoHide()
            }
        }
        .onDisappear {
            hudHideTask?.cancel()
            hudHideTask = nil
            // Ensure closing the player window cleanly stops audio and releases DriveLease + IOPMAssertion.
            if viewModel.isShowingPlayer || engine.isActive {
                viewModel.stopPlayback()
            }
        }
    }

    private func handleHUDHoverChange(_ hovering: Bool) {
        isHoveringHUD = hovering
        if hovering {
            isHUDVisible = true
            hudHideTask?.cancel()
        } else {
            scheduleHUDAutoHide()
        }
    }

    private func revealHUDAndScheduleAutoHide() {
        if !isHUDVisible {
            isHUDVisible = true
        }
        scheduleHUDAutoHide()
    }

    private func scheduleHUDAutoHide(delaySeconds: Double = 2.8) {
        hudHideTask?.cancel()
        hudHideTask = Task {
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled else { return }
            if !isHoveringHUD && !isScrubbing && !showTrackPopover && engine.lastError == nil {
                if !engine.isPaused || engine.isDiscMenuActive {
                    isHUDVisible = false
                }
            }
        }
    }

    private func clampedTime(_ value: Double) -> Double {
        let maxDuration = max(engine.duration, 1)
        guard value.isFinite else { return 0 }
        return min(max(value, 0), maxDuration)
    }

    private var statsOSDCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Playback Stats (I)")
                .font(.system(.caption, design: .monospaced).bold())
                .foregroundStyle(.yellow)
            Text("Resolution: \(engine.videoResolution.isEmpty ? "-" : engine.videoResolution)")
            Text("Transfer:   \(engine.hdrTransferMode.rawValue)")
            Text("Renderer:   \(engine.activeVideoOutput)")
            Text("HW Decoder: \(engine.activeHardwareDecoder)")
            Text(String(format: "Video FPS:  %.2f fps", engine.estimatedFPS))
            Text(String(format: "Bitrate:    %.0f kbps", engine.videoBitrateKbps))
            Text("Mode:       \(engine.mode == .menu ? "Menu (bd://menu)" : "Title (\(viewModel.activePlaylist?.mplsFileName ?? "file"))")")
        }
        .font(.system(.caption2, design: .monospaced))
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
    }

    private var menuSubtitleWarningBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.yellow)
            Text("菜单模式下加载外挂 ASS 字幕在切章节时可能出现时间轴偏移（mpv#18481）。")
                .font(.caption)
            Spacer()
            if let fallbackTitle = viewModel.activePlaylist ?? viewModel.currentInspection?.titles.first {
                Button("切回标题模式保障同步") {
                    viewModel.playTitle(fallbackTitle, resumeFromBookmark: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    private var bdMenuRemotePad: some View {
        VStack(spacing: 8) {
            Text("蓝光菜单遥控器 (discnav)")
                .font(.caption.bold())
            VStack(spacing: 4) {
                Button { engine.sendDiscNav(.up) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.bordered)
                HStack(spacing: 6) {
                    Button { engine.sendDiscNav(.left) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(.bordered)
                    Button("OK") { engine.sendDiscNav(.select) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Button { engine.sendDiscNav(.right) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(.bordered)
                }
                Button { engine.sendDiscNav(.down) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.bordered)
            }
            HStack(spacing: 6) {
                Button("主菜单") { engine.sendDiscNav(.menu) }
                    .controlSize(.mini)
                Button("弹出菜单") { engine.sendDiscNav(.popup) }
                    .controlSize(.mini)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var topHUD: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.stopPlayback()
            } label: {
                Label("返回碟片", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)

            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.currentInspection?.metadata.title ?? engine.mediaTitle)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if let playlist = viewModel.activePlaylist, engine.mode == .title {
                        Text(playlist.mplsFileName)
                            .font(.system(.caption, design: .monospaced))
                    }
                    if !engine.videoResolution.isEmpty {
                        Text(engine.videoResolution)
                            .font(.caption)
                    }
                    if engine.hdrTransferMode.isHDR {
                        Text(engine.hdrTransferMode.rawValue)
                            .font(.caption.bold())
                            .foregroundStyle(.purple)
                    }
                    Text(engine.activeHardwareDecoder)
                        .font(.system(.caption, design: .monospaced))
                }
                .foregroundStyle(.secondary)
            }

            Spacer()

            if viewModel.currentInspection?.mediaType == .bluRay || viewModel.currentInspection?.mediaType == .uhdBluRay {
                if engine.mode == .menu {
                    Button("遥控器") {
                        showMenuRemote.toggle()
                    }
                    .buttonStyle(.bordered)
                    if let fallbackTitle = viewModel.activePlaylist ?? viewModel.currentInspection?.titles.first {
                        Button("切回标题模式") {
                            viewModel.playTitle(fallbackTitle, resumeFromBookmark: false)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("菜单模式") {
                        viewModel.playMenuMode()
                    }
                    .buttonStyle(.bordered)
                }
            }

            Button {
                engine.showStatsOverlay.toggle()
            } label: {
                Image(systemName: "info.circle")
            }
            .buttonStyle(.bordered)
            .help("播放统计 OSD (I)")

            Button {
                engine.isAlwaysOnTop.toggle()
            } label: {
                Image(systemName: engine.isAlwaysOnTop ? "pin.fill" : "pin")
            }
            .buttonStyle(.bordered)
            .help("窗口置顶")

            Button {
                showTrackPopover.toggle()
            } label: {
                Label("音轨 / 字幕", systemImage: "captions.bubble")
            }
            .buttonStyle(.bordered)
            .popover(isPresented: $showTrackPopover, arrowEdge: .bottom) {
                TrackPopoverView(viewModel: viewModel, engine: engine)
            }

            Button {
                showPlaylistDrawer.toggle()
            } label: {
                Label("选集 / 章节", systemImage: "list.bullet")
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var bottomHUD: some View {
        VStack(spacing: 10) {
            // Scrubber + Timecodes
            HStack(spacing: 10) {
                Text(formatTime(isScrubbing ? scrubTime : engine.currentTime))
                    .font(.system(.caption, design: .monospaced))
                    .frame(minWidth: 56, alignment: .trailing)

                Slider(
                    value: Binding(
                        get: { clampedTime(isScrubbing ? scrubTime : engine.currentTime) },
                        set: { scrubTime = clampedTime($0) }
                    ),
                    in: 0...max(engine.duration, 1),
                    onEditingChanged: { editing in
                        if editing {
                            scrubTime = clampedTime(engine.currentTime)
                            isScrubbing = true
                            hudHideTask?.cancel()
                        } else {
                            let target = clampedTime(scrubTime)
                            isScrubbing = false
                            engine.seek(to: target)
                            scheduleHUDAutoHide()
                        }
                    }
                )

                Text(formatTime(engine.duration))
                    .font(.system(.caption, design: .monospaced))
                    .frame(minWidth: 56, alignment: .leading)
            }

            // Transport & Quick Controls
            HStack(spacing: 14) {
                Button { engine.previousChapter() } label: {
                    Image(systemName: "backward.end.fill")
                }
                .buttonStyle(.plain)

                Button { engine.seekRelative(-10) } label: {
                    Image(systemName: "gobackward.10")
                }
                .buttonStyle(.plain)

                Button { engine.togglePause() } label: {
                    Image(systemName: engine.isPaused ? "play.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 28))
                }
                .buttonStyle(.plain)

                Button { engine.seekRelative(10) } label: {
                    Image(systemName: "goforward.10")
                }
                .buttonStyle(.plain)

                Button { engine.nextChapter() } label: {
                    Image(systemName: "forward.end.fill")
                }
                .buttonStyle(.plain)

                Divider().frame(height: 18)

                Button { engine.toggleMute() } label: {
                    Image(systemName: engine.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                .buttonStyle(.plain)

                Slider(
                    value: Binding(
                        get: { volumeDraft ?? engine.volume },
                        set: { newValue in
                            let clamped = min(max(newValue, 0), 130)
                            volumeDraft = clamped
                            let now = ProcessInfo.processInfo.systemUptime
                            if now - lastVolumeDispatchUptime >= 0.033 {
                                lastVolumeDispatchUptime = now
                                engine.setVolume(clamped)
                            }
                        }
                    ),
                    in: 0...130,
                    onEditingChanged: { editing in
                        if !editing {
                            if let finalVolume = volumeDraft {
                                lastVolumeDispatchUptime = ProcessInfo.processInfo.systemUptime
                                engine.setVolume(finalVolume)
                            }
                            volumeDraft = nil
                        }
                    }
                )
                .frame(width: 90)

                Spacer()

                Menu(String(format: "%.2gx", engine.playbackSpeed)) {
                    ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { speed in
                        Button(String(format: "%.2gx", speed)) {
                            engine.setSpeed(speed)
                        }
                    }
                }
                .frame(width: 68)

                Button(engine.deinterlaceMode.rawValue) {
                    engine.cycleDeinterlaceMode()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var playlistAndChapterDrawer: some View {
        List {
            if !engine.chapters.isEmpty {
                Section("章节 (Chapters)") {
                    ForEach(engine.chapters) { chapter in
                        Button {
                            engine.selectChapter(chapter.id)
                        } label: {
                            HStack {
                                Image(systemName: chapter.id == engine.currentChapterIndex ? "play.fill" : "bookmark")
                                    .foregroundStyle(chapter.id == engine.currentChapterIndex ? .blue : .secondary)
                                Text(chapter.title)
                                    .lineLimit(1)
                                Spacer()
                                Text(formatTime(chapter.startSeconds))
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let titles = viewModel.currentInspection?.titles, !titles.isEmpty {
                Section("碟片标题 (Playlists)") {
                    ForEach(titles) { title in
                        Button {
                            viewModel.playTitle(title, resumeFromBookmark: false)
                        } label: {
                            HStack {
                                Text(title.mplsFileName)
                                    .font(.system(.caption, design: .monospaced))
                                Text(title.formattedDuration)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if viewModel.activePlaylist?.playlistID == title.playlistID {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .foregroundStyle(.blue)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
