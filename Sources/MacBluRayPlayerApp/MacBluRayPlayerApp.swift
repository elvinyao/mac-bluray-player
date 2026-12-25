import DiscCore
import PlayerEngine
import SwiftUI

@main
struct MacBluRayPlayerApp: App {
    var body: some Scene {
        WindowGroup("MacBluRayPlayer") {
            BootstrapDiagnosticsView()
                .frame(minWidth: 720, minHeight: 480)
        }
        .windowResizability(.contentMinSize)
    }
}

private struct BootstrapDiagnosticsView: View {
    @State private var diagnostics: [DiagnosticItem] = []
    @State private var mpvProbePassed: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "opticaldisc.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("MacBluRayPlayer")
                        .font(.title2.bold())
                    Text("Phase 0 Bootstrap · Apple Silicon Native (libmpv + libbluray)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh Checks") {
                    refresh()
                }
            }

            Divider()

            HStack(spacing: 12) {
                Label(
                    mpvProbePassed ? "libmpv Handle Probe: OK" : "libmpv Handle Probe: Failed",
                    systemImage: mpvProbePassed ? "checkmark.circle.fill" : "xmark.circle.fill"
                )
                .foregroundStyle(mpvProbePassed ? .green : .red)
                Spacer()
                Text("GPL-3.0-or-later")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            List(diagnostics) { item in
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
            refresh()
        }
    }

    private func refresh() {
        diagnostics = EnvironmentDoctor().runBaselineChecks()
        mpvProbePassed = MPVRuntimeProbe.verifyHandleLifecycle()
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
