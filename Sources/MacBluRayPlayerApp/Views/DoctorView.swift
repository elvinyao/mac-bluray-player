import DiscCore
import SwiftUI

/// Full Phase 2 Environment Doctor panel: 4-card readiness summary, MakeMKV/LibreDrive deep probe,
/// Mach-O arm64 & libaacs >= 0.12.0 validation, KEYDB.cfg importer, DVD RPC-2 & TCC checks.
struct DoctorView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow

                if let capabilities = viewModel.diagnosticReport?.capabilities, !capabilities.isEmpty {
                    capabilityGrid(capabilities)
                }

                decryptionConfigBox

                if let probe = viewModel.diagnosticReport?.makeMKVProbe, !probe.drives.isEmpty {
                    hardwareDrivesBox(probe.drives)
                }

                diagnosticsListBox
            }
            .padding(20)
        }
        .onAppear {
            if viewModel.diagnosticReport == nil {
                viewModel.runFullDiagnostics(includeMakeMKVProbe: true)
            } else {
                viewModel.refreshDiagnostics()
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Environment Doctor & 解密向导")
                    .font(.title2.bold())
                Text("校验 arm64 动态库、MakeMKV 授权与 LibreDrive 4K UHD 状态、KEYDB.cfg、DVD 2 区 RPC-2 与 BD-J Java")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("导入 KEYDB.cfg…") {
                viewModel.importKeyDBPanel()
            }
            .buttonStyle(.bordered)

            Button {
                viewModel.runFullDiagnostics(includeMakeMKVProbe: true)
            } label: {
                if viewModel.isRunningDeepDiagnostics {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("深度探测中…")
                    }
                } else {
                    Label("深度硬件与 MakeMKV 检测", systemImage: "stethoscope")
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isRunningDeepDiagnostics)
        }
    }

    private func capabilityGrid(_ capabilities: [CapabilityReadiness]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 12)], spacing: 12) {
            ForEach(capabilities) { cap in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: iconName(for: cap.severity))
                            .foregroundStyle(color(for: cap.severity))
                        Text(cap.title)
                            .font(.headline)
                            .lineLimit(1)
                    }
                    Text(cap.statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(color(for: cap.severity).opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(color(for: cap.severity).opacity(0.25), lineWidth: 1)
                )
            }
        }
    }

    private var decryptionConfigBox: some View {
        GroupBox("蓝光解密桥接与软区码设置") {
            Form {
                Picker("蓝光解密后端", selection: $viewModel.decryptionBackend) {
                    ForEach(DecryptionBackend.allCases, id: \.self) { backend in
                        Text(backend.rawValue).tag(backend)
                    }
                }

                Picker("蓝光软区码 (libbluray)", selection: $viewModel.bluRayRegion) {
                    ForEach(BluRayRegion.allCases, id: \.self) { region in
                        Text(region.displayName).tag(region)
                    }
                }

                let resolved = viewModel.currentDecryptionBridge().resolvedEnvironment()
                LabeledContent("LIBAACS_PATH (自动省略 .dylib)") {
                    Text(resolved.libaacsPath ?? "(未设置)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                LabeledContent("运行时句柄探针") {
                    Label(
                        viewModel.mpvProbePassed ? "libmpv OK · GPL-3.0-or-later" : "libmpv Probe Failed",
                        systemImage: viewModel.mpvProbePassed ? "checkmark.circle.fill" : "xmark.circle.fill"
                    )
                    .foregroundStyle(viewModel.mpvProbePassed ? .green : .red)
                }
            }
            .padding(8)
        }
    }

    private func hardwareDrivesBox(_ drives: [MakeMKVDriveReport]) -> some View {
        GroupBox("光驱内芯与 4K UHD LibreDrive 报告 (MakeMKV)") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(drives) { drv in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(drv.driveName)
                                .font(.headline)
                            Spacer()
                            Text(drv.libreDriveStatus.rawValue)
                                .font(.caption.bold())
                                .foregroundStyle(drv.libreDriveStatus == .enabled ? .green : .orange)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((drv.libreDriveStatus == .enabled ? Color.green : Color.orange).opacity(0.14), in: Capsule())
                        }
                        if !drv.devicePath.isEmpty || drv.firmwareInfo != nil {
                            Text([drv.devicePath, drv.drivePlatform, drv.firmwareInfo].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if !drv.uhdGuidance.isEmpty {
                            Text(drv.uhdGuidance)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(6)
        }
    }

    private var diagnosticsListBox: some View {
        GroupBox("逐项环境诊断 (\(viewModel.diagnostics.count))") {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(viewModel.diagnostics) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: iconName(for: item.severity))
                            .foregroundStyle(color(for: item.severity))
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title)
                                .font(.headline)
                            Text(item.summary)
                                .font(.subheadline)
                            if let detail = item.detail {
                                Text(detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    if item.id != viewModel.diagnostics.last?.id {
                        Divider()
                    }
                }
            }
            .padding(8)
        }
    }

    private func iconName(for severity: DiagnosticSeverity) -> String {
        switch severity {
        case .ok: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        case .info: return "info.circle.fill"
        }
    }

    private func color(for severity: DiagnosticSeverity) -> Color {
        switch severity {
        case .ok: return .green
        case .warning: return .orange
        case .error: return .red
        case .info: return .blue
        }
    }
}
