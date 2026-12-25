import DiscCore
import SwiftUI

/// Environment Doctor & decryption settings panel (Phase 0/1 baseline, expanded with LibreDrive & RPC-2 in Phase 2).
struct DoctorView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Environment Doctor & 解密配置")
                        .font(.title2.bold())
                    Text("检测 Apple Silicon 架构、libmpv / libbluray、MakeMKV (libmmbd_new) 与 libdvdcss 状态")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("重新检测") {
                    viewModel.refreshDiagnostics()
                }
            }

            GroupBox("光盘解密与区码设置") {
                Form {
                    Picker("蓝光解密后端", selection: $viewModel.decryptionBackend) {
                        ForEach(DecryptionBackend.allCases, id: \.self) { backend in
                            Text(backend.rawValue).tag(backend)
                        }
                    }

                    Picker("蓝光软区码", selection: $viewModel.bluRayRegion) {
                        ForEach(BluRayRegion.allCases, id: \.self) { region in
                            Text(region.displayName).tag(region)
                        }
                    }

                    let resolved = viewModel.currentDecryptionBridge().resolvedEnvironment()
                    LabeledContent("LIBAACS_PATH (无 .dylib 后缀)") {
                        Text(resolved.libaacsPath ?? "(未设置)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
            }

            HStack(spacing: 12) {
                Label(
                    viewModel.mpvProbePassed ? "libmpv Handle Probe: OK" : "libmpv Handle Probe: Failed",
                    systemImage: viewModel.mpvProbePassed ? "checkmark.circle.fill" : "xmark.circle.fill"
                )
                .foregroundStyle(viewModel.mpvProbePassed ? .green : .red)
                Spacer()
                Text("GPL-3.0-or-later")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            List(viewModel.diagnostics) { item in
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
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
        }
        .padding(20)
        .onAppear {
            viewModel.refreshDiagnostics()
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
