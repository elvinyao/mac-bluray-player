import AppKit
import DiscCore
import SwiftUI

/// Disc browser displaying Japanese/English BDMT metadata, cover art, encryption badges,
/// and clip-graph classified playlists (Main Feature, Episodes, Play All, Extras).
struct LibraryHomeView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        Group {
            if viewModel.isInspecting {
                VStack(spacing: 14) {
                    ProgressView()
                        .controlSize(.large)
                    Text(viewModel.inspectionHint)
                        .font(.headline)
                    Text("请保持光盘连接，避免其他程序同时占用光驱。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let inspection = viewModel.currentInspection {
                discContentView(inspection)
            } else {
                emptyStateView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "opticaldisc")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("插入蓝光 / DVD 光盘，或打开本地 BDMV / ISO")
                .font(.title3.bold())
            Text("从左侧选择已识别的 USB 蓝光/DVD 光驱，或点击下方按钮打开本地文件夹、ISO 镜像或视频文件。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
            HStack(spacing: 12) {
                Button("打开文件夹 / ISO / 视频…") {
                    viewModel.openLocalSourcePanel()
                }
                .buttonStyle(.borderedProminent)
                Button("环境诊断 (Environment Doctor)") {
                    viewModel.selectedDestination = .doctor
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(32)
    }

    private func discContentView(_ inspection: DiscInspectionResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerCard(inspection)

                if let warning = inspection.warningMessage {
                    let advice = DecryptionErrorAdvisor.advise(
                        rawError: warning,
                        aacsErrorCode: inspection.aacsErrorCode,
                        isUHD: inspection.mediaType == .uhdBluRay
                    )
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(advice?.title ?? warning)
                                    .font(.subheadline.bold())
                                if let cause = advice?.cause {
                                    Text(cause)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let steps = advice?.steps {
                                    ForEach(Array(steps.enumerated()), id: \.offset) { idx, step in
                                        Text("\(idx + 1). \(step)")
                                            .font(.caption)
                                    }
                                }
                            }
                            Spacer()
                            Button("检查环境") {
                                viewModel.selectedDestination = .doctor
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }

                if inspection.titles.isEmpty {
                    Text("未解析到可播放的标题列表。如果是加密商业盘，请先在 Environment Doctor 检查 MakeMKV (libmmbd_new) 或 KEYDB.cfg 配置。")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    playlistSection(title: "正片 / 剧集", titles: inspection.titles.filter {
                        $0.category == .mainFeature || $0.category == .episode
                    })
                    playlistSection(title: "全集连播 (Play All)", titles: inspection.titles.filter {
                        $0.category == .playAll
                    })
                    playlistSection(title: "疑似 ScreenPass 混淆列表", titles: inspection.titles.filter {
                        $0.category == .obfuscated
                    })
                    playlistSection(title: "特典 / 菜单 / 片段 (Extras)", titles: inspection.titles.filter {
                        $0.category == .extra
                    })
                }
            }
            .padding(24)
        }
    }

    private func headerCard(_ inspection: DiscInspectionResult) -> some View {
        HStack(alignment: .top, spacing: 18) {
            coverThumbnailView(inspection.metadata.thumbnails.first?.resolvedURL)

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(inspection.metadata.title)
                        .font(.title2.bold())
                    if let setNum = inspection.metadata.setNumber,
                       let total = inspection.metadata.totalSets, total > 1 {
                        Text("Disc \(setNum)/\(total)")
                            .font(.caption.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(.secondary.opacity(0.15), in: Capsule())
                    }
                }

                Text(inspection.sourceURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 8) {
                    badge(inspection.mediaType.rawValue, color: inspection.mediaType == .uhdBluRay ? .purple : .blue)
                    if inspection.aacsDetected {
                        badge(
                            inspection.aacsHandled ? "AACS 已解密" : "AACS 未解密",
                            color: inspection.aacsHandled ? .green : .red
                        )
                    }
                    if inspection.bdjDetected {
                        badge("BD-J", color: .indigo)
                    }
                    if let discID = inspection.discID {
                        badge("ID: \(discID.prefix(8))", color: .secondary)
                    }
                }

                HStack(spacing: 10) {
                    if let primary = inspection.titles.first {
                        Button {
                            viewModel.playTitle(primary, resumeFromBookmark: false)
                        } label: {
                            Label("播放主标题 (\(primary.mplsFileName))", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if let bookmark = viewModel.activeBookmark,
                       let match = inspection.titles.first(where: { $0.playlistID == bookmark.playlistID }) {
                        Button {
                            viewModel.playTitle(match, resumeFromBookmark: true)
                        } label: {
                            Label("继续观看 (\(formatSeconds(bookmark.positionSeconds)))", systemImage: "gobackward")
                        }
                        .buttonStyle(.bordered)
                    }

                    if inspection.mediaType == .bluRay || inspection.mediaType == .uhdBluRay {
                        Button {
                            viewModel.playMenuMode()
                        } label: {
                            Label("实验性菜单模式", systemImage: "menubar.rectangle")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func coverThumbnailView(_ url: URL?) -> some View {
        DiscCoverThumbnailView(url: url)
    }

    @ViewBuilder
    private func playlistSection(title: String, titles: [PlaylistTitle]) -> some View {
        if !titles.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("\(title) (\(titles.count))")
                    .font(.headline)

                VStack(spacing: 8) {
                    ForEach(titles) { item in
                        playlistRow(item)
                    }
                }
            }
        }
    }

    private func playlistRow(_ item: PlaylistTitle) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(item.mplsFileName)
                        .font(.system(.body, design: .monospaced).bold())
                    Text(item.formattedDuration)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !item.videoSummary.isEmpty {
                        badge(item.videoSummary, color: item.isInterlaced ? .orange : .blue)
                    }
                    if !item.chapters.isEmpty {
                        Text("\(item.chapters.count) 章节")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 12) {
                    if !item.audioTracks.isEmpty {
                        let audioSummary = item.audioTracks.prefix(3).map {
                            [$0.language.uppercased(), $0.codec].filter { !$0.isEmpty }.joined(separator: " ")
                        }.joined(separator: " / ")
                        Label(audioSummary, systemImage: "speaker.wave.2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !item.subtitleTracks.isEmpty {
                        Label("\(item.subtitleTracks.count) PGS 字幕", systemImage: "captions.bubble")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if let bookmark = viewModel.activeBookmark, bookmark.playlistID == item.playlistID {
                Button("续播") {
                    viewModel.playTitle(item, resumeFromBookmark: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                viewModel.playTitle(item, resumeFromBookmark: false)
            } label: {
                Label("播放", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.bold())
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func formatSeconds(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

private struct DiscCoverThumbnailView: View {
    let url: URL?
    @State private var loadedImage: NSImage?

    var body: some View {
        Group {
            if let loadedImage {
                Image(nsImage: loadedImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 144, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.blue.opacity(0.14))
                    Image(systemName: "opticaldisc.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(.blue)
                }
                .frame(width: 144, height: 96)
            }
        }
        .task(id: url) {
            loadedImage = nil
            guard let url else { return }
            let data: Data? = await Task.detached(priority: .utility) {
                try? Data(contentsOf: url, options: [.mappedIfSafe])
            }.value
            guard !Task.isCancelled, let data else { return }
            loadedImage = NSImage(data: data)
        }
    }
}

