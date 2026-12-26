import AppKit
import DiscCore
import SwiftUI

@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (@MainActor () -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct MacBluRayPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        Window("MacBluRayPlayer", id: "main") {
            MainContentView(viewModel: viewModel)
                .frame(minWidth: 960, minHeight: 600)
                .onAppear {
                    let targetViewModel = viewModel
                    appDelegate.onWillTerminate = { [weak targetViewModel] in
                        targetViewModel?.shutdown()
                    }
                    targetViewModel.start()
                }
                .alert(
                    "提示",
                    isPresented: Binding(
                        get: { viewModel.alertMessage != nil },
                        set: { if !$0 { viewModel.alertMessage = nil } }
                    )
                ) {
                    Button("确定", role: .cancel) {}
                } message: {
                    Text(viewModel.alertMessage ?? "")
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开文件夹 / ISO / 视频…") {
                    viewModel.openLocalSourcePanel()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("加载外挂字幕…") {
                    viewModel.openExternalSubtitlePanel()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!viewModel.isShowingPlayer)
            }

            CommandMenu("播放") {
                Button(viewModel.engine.isPaused ? "播放" : "暂停") {
                    viewModel.engine.togglePause()
                }
                .keyboardShortcut(.space, modifiers: [])
                .disabled(!viewModel.isShowingPlayer)

                Button("快退 10 秒") {
                    viewModel.engine.seekRelative(-10)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .disabled(!viewModel.isShowingPlayer || viewModel.engine.isDiscMenuActive)

                Button("快进 10 秒") {
                    viewModel.engine.seekRelative(10)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .disabled(!viewModel.isShowingPlayer || viewModel.engine.isDiscMenuActive)

                Divider()

                Button("切换去隔行 / IVTC 模式") {
                    viewModel.engine.cycleDeinterlaceMode()
                }
                .keyboardShortcut("d", modifiers: [])
                .disabled(!viewModel.isShowingPlayer)

                Button("字幕提前 100ms") {
                    viewModel.engine.adjustSubtitleDelay(by: -0.1)
                }
                .keyboardShortcut("[", modifiers: [])
                .disabled(!viewModel.isShowingPlayer)

                Button("字幕延后 100ms") {
                    viewModel.engine.adjustSubtitleDelay(by: 0.1)
                }
                .keyboardShortcut("]", modifiers: [])
                .disabled(!viewModel.isShowingPlayer)

                Divider()

                Button("显示 / 隐藏播放统计 OSD") {
                    viewModel.engine.showStatsOverlay.toggle()
                }
                .keyboardShortcut("i", modifiers: [])
                .disabled(!viewModel.isShowingPlayer)
            }
        }
    }
}

private struct MainContentView: View {
    @ObservedObject var viewModel: AppViewModel

    var body: some View {
        if viewModel.isShowingPlayer {
            PlayerView(viewModel: viewModel, engine: viewModel.engine)
        } else {
            NavigationSplitView {
                sidebar
            } detail: {
                switch viewModel.selectedDestination {
                case .doctor:
                    DoctorView(viewModel: viewModel)
                case .tools:
                    ToolsView(
                        viewModel: viewModel,
                        ripManager: viewModel.ripManager,
                        burnManager: viewModel.burnManager
                    )
                case .drive, .localSource, .none:
                    LibraryHomeView(viewModel: viewModel)
                }
            }
        }
    }

    private var sidebar: some View {
        List(selection: $viewModel.selectedDestination) {
            Section("光驱 (Optical Drives)") {
                if viewModel.driveMonitor.drives.isEmpty {
                    Label("未检测到光盘", systemImage: "opticaldisc")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.driveMonitor.drives) { drive in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(drive.displayTitle)
                                    .lineLimit(1)
                                Text("\(drive.mediaType.rawValue) · \(drive.bsdName)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if drive.isEjectable {
                                Button {
                                    viewModel.ejectDrive(drive)
                                } label: {
                                    Image(systemName: "eject.fill")
                                }
                                .buttonStyle(.plain)
                                .help("安全退盘")
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            viewModel.inspectDrive(drive)
                        }
                        .tag(SidebarDestination.drive(drive.id))
                    }
                }
            }

            Section("来源与工具") {
                Button {
                    viewModel.openLocalSourcePanel()
                } label: {
                    Label("打开 BDMV / ISO / 文件…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.plain)
                .tag(SidebarDestination.localSource)

                Label("翻录与刻录工作台", systemImage: "flame")
                    .tag(SidebarDestination.tools)

                Label("Environment Doctor", systemImage: "stethoscope")
                    .tag(SidebarDestination.doctor)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 220, ideal: 250)
        .onChange(of: viewModel.selectedDestination) { _, newDestination in
            if case let .drive(driveID) = newDestination,
               let drive = viewModel.driveMonitor.drives.first(where: { $0.id == driveID }),
               viewModel.shouldInspectSelectedDrive(drive) {
                viewModel.inspectDrive(drive)
            }
        }
    }
}
