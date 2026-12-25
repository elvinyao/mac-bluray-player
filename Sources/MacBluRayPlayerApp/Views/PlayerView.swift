import DiscCore
import PlayerEngine
import SwiftUI

/// Native player view embedding `MPVVideoView` with floating HUD, chapter scrubber,
/// track/subtitle popover, and collapsible episode/chapter drawer.
struct PlayerView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var engine: MPVEngine

    @State private var showTrackPopover = false
    @State private var showPlaylistDrawer = false
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black

                MPVVideoView(engine: engine) { subtitleURL in
                    engine.addExternalSubtitle(url: subtitleURL)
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

                VStack {
                    topHUD
                    Spacer()
                    bottomHUD
                }
                .padding(16)
            }

            if showPlaylistDrawer {
                Divider()
                playlistAndChapterDrawer
                    .frame(width: 280)
                    .background(.regularMaterial)
            }
        }
    }

    private var topHUD: some View {
        HStack(spacing: 12) {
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
                    if let playlist = viewModel.activePlaylist {
                        Text(playlist.mplsFileName)
                            .font(.system(.caption, design: .monospaced))
                    }
                    if !engine.videoResolution.isEmpty {
                        Text(engine.videoResolution)
                            .font(.caption)
                    }
                    Text(engine.activeHardwareDecoder)
                        .font(.system(.caption, design: .monospaced))
                    Text(engine.mode == .menu ? "Menu Mode" : "Title Mode")
                        .font(.caption.bold())
                }
                .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showTrackPopover.toggle()
            } label: {
                Label("音轨 / 字幕 / 去隔行", systemImage: "captions.bubble")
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
                        get: { isScrubbing ? scrubTime : engine.currentTime },
                        set: { scrubTime = $0 }
                    ),
                    in: 0...max(engine.duration, 1),
                    onEditingChanged: { editing in
                        isScrubbing = editing
                        if !editing {
                            engine.seek(to: scrubTime)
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
                .keyboardShortcut(.space, modifiers: [])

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
                        get: { engine.volume },
                        set: { engine.setVolume($0) }
                    ),
                    in: 0...130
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
