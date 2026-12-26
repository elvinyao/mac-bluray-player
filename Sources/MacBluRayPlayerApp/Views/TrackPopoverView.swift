import DiscCore
import PlayerEngine
import SwiftUI

/// Popover for audio tracks, PGS/external subtitles, ±ms delay, HDR subtitle peak luminance,
/// and 4-mode Japanese deinterlace/IVTC.
struct TrackPopoverView: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var engine: MPVEngine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Audio Tracks
                VStack(alignment: .leading, spacing: 6) {
                    Label("音轨 (Audio)", systemImage: "speaker.wave.2")
                        .font(.headline)
                    if engine.audioTracks.isEmpty {
                        Text("无可用音轨").font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(engine.audioTracks) { track in
                            Button {
                                engine.selectAudioTrack(track.id)
                            } label: {
                                HStack {
                                    Image(systemName: track.id == engine.selectedAudioTrackID ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(track.id == engine.selectedAudioTrackID ? .blue : .secondary)
                                    Text(track.displayLabel)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()

                // Subtitle Tracks & External Subtitle Controls
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("字幕 (PGS / 外挂)", systemImage: "captions.bubble")
                            .font(.headline)
                        Spacer()
                        Button("加载外挂字幕…") {
                            viewModel.openExternalSubtitlePanel()
                        }
                        .controlSize(.small)
                    }

                    Button {
                        engine.selectSubtitleTrack(0)
                    } label: {
                        HStack {
                            Image(systemName: engine.selectedSubtitleTrackID == 0 ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(engine.selectedSubtitleTrackID == 0 ? .blue : .secondary)
                            Text("关闭字幕 (Off)")
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)

                    ForEach(engine.subtitleTracks) { track in
                        Button {
                            engine.selectSubtitleTrack(track.id)
                        } label: {
                            HStack {
                                Image(systemName: track.id == engine.selectedSubtitleTrackID ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(track.id == engine.selectedSubtitleTrackID ? .blue : .secondary)
                                Text(track.displayLabel)
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }

                    HStack(spacing: 8) {
                        Text("时间轴偏移:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("-50ms") { engine.adjustSubtitleDelay(by: -0.05) }
                            .controlSize(.mini)
                        Text(String(format: "%+.0f ms", engine.subtitleDelaySeconds * 1000))
                            .font(.system(.caption, design: .monospaced))
                            .frame(minWidth: 58)
                        Button("+50ms") { engine.adjustSubtitleDelay(by: 0.05) }
                            .controlSize(.mini)
                        Button("重置") { engine.setSubtitleDelay(0) }
                            .controlSize(.mini)
                    }
                    .padding(.top, 4)
                }

                Divider()

                // HDR Subtitle Peak Luminance (applies under vo=gpu-next; disabled under SDR vo=libmpv OpenGL)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("HDR 字幕峰值设置", systemImage: "sun.max")
                            .font(.headline)
                        Spacer()
                        if engine.supportsNativeMetalEDR {
                            Text(engine.hdrTransferMode.rawValue)
                                .font(.caption2.bold())
                                .foregroundStyle(engine.hdrTransferMode.isHDR ? .purple : .secondary)
                        } else {
                            Text("SDR 渲染器已禁用")
                                .font(.caption2.bold())
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack {
                        Text("PGS 图形字幕:")
                            .font(.caption)
                            .frame(width: 82, alignment: .leading)
                        Slider(value: $engine.imageSubsHDRPeak, in: 40...500, step: 10)
                        Text("\(Int(engine.imageSubsHDRPeak)) nit")
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 52, alignment: .trailing)
                    }
                    .disabled(!engine.supportsNativeMetalEDR)
                    .opacity(engine.supportsNativeMetalEDR ? 1.0 : 0.5)

                    HStack {
                        Text("ASS/SRT 字幕:")
                            .font(.caption)
                            .frame(width: 82, alignment: .leading)
                        Slider(value: $engine.subHDRPeak, in: 40...500, step: 10)
                        Text("\(Int(engine.subHDRPeak)) nit")
                            .font(.system(.caption, design: .monospaced))
                            .frame(width: 52, alignment: .trailing)
                    }
                    .disabled(!engine.supportsNativeMetalEDR)
                    .opacity(engine.supportsNativeMetalEDR ? 1.0 : 0.5)

                    if !engine.supportsNativeMetalEDR {
                        Text("说明：当前使用 vo=libmpv OpenGL 渲染，HDR 画面自动色调映射为 SDR，以上滑块在原生 vo=gpu-next Metal EDR 渲染器启用后方可生效。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                // Deinterlace & IVTC (1080i concerts / 480i anime)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("去隔行 / IVTC", systemImage: "waveform.path.ecg")
                            .font(.headline)
                        Spacer()
                        Text("hwdec: \(engine.activeHardwareDecoder)")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    Picker("去隔行模式", selection: $engine.deinterlaceMode) {
                        ForEach(DeinterlaceMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()

                    Text("提示：隔行源或启用 BWDIF/IVTC 时会自动切换为 videotoolbox-copy，防止 macOS 零拷贝跳过滤镜。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .frame(width: 360, height: 480)
    }
}
