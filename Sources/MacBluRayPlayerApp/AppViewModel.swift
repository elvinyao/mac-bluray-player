import AppKit
import Combine
import DiscCore
import DiscTools
import Foundation
import PlayerEngine
import SwiftUI
import UniformTypeIdentifiers

public enum SidebarDestination: Hashable {
    case drive(String)
    case localSource
    case tools
    case doctor
}

/// Central macOS application state coordinating `OpticalDriveMonitor`, `DriveSessionCoordinator`,
/// `DiscInspector`, `DiscBookmarkStore`, `MPVEngine`, `RipJobManager`, and `BurnJobManager`.
@MainActor
public final class AppViewModel: ObservableObject {
    @Published public var selectedDestination: SidebarDestination? = .localSource
    @Published public var decryptionBackend: DecryptionBackend
    @Published public var bluRayRegion: BluRayRegion = .regionA {
        didSet {
            engine.bluRayRegion = bluRayRegion
        }
    }

    @Published public var currentInspection: DiscInspectionResult?
    @Published public var isInspecting: Bool = false
    @Published public var inspectionHint: String = ""
    @Published public var activeBookmark: DiscBookmark?
    @Published public var activePlaylist: PlaylistTitle?
    @Published public var isShowingPlayer: Bool = false
    @Published public var alertMessage: String?

    @Published public var diagnostics: [DiagnosticItem] = []
    @Published public var diagnosticReport: EnvironmentDiagnosticReport?
    @Published public var isRunningDeepDiagnostics: Bool = false
    @Published public var mpvProbePassed: Bool = false

    // Hoisted ToolsView state so switching sidebar tabs never resets selections or active tab.
    @Published public var toolsSelectedTab: Int = 0
    @Published public var toolsSelectedDriveID: String = ""
    @Published public var toolsRipDiscIndex: Int = 0
    @Published public var toolsBackupFolderName: String = "JP_BD_BACKUP"
    @Published public var toolsRemuxInputURL: URL?
    @Published public var toolsTranscodeInputURL: URL?
    @Published public var toolsTranscodePreset: VideoToolboxTranscodePreset = .archiveHEVC
    @Published public var toolsBurnSourceKind: BurnSourceKind = .bdmvUDF250
    @Published public var toolsBurnSourceURL: URL?
    @Published public var toolsBurnVolumeName: String = "BD_ARCHIVE"
    @Published public var toolsBurnVerify: Bool = true
    @Published public var toolsEraseMode: DiscEraseMode = .quick

    public let driveMonitor = OpticalDriveMonitor()
    public let engine = MPVEngine()
    public let sessionCoordinator = DriveSessionCoordinator()
    public let bookmarkStore: DiscBookmarkStore
    /// Hoisted out of `ToolsView` so switching sidebar tabs never destroys running rip/burn jobs.
    public let ripManager = RipJobManager()
    public let burnManager = BurnJobManager()

    private var activeLease: DriveLease?
    private var activeDriveID: String?
    private var inspectionTask: Task<Void, Never>?
    private var activeInspectionToken: UUID?
    private var hasStarted = false
    private var cancellables: Set<AnyCancellable> = []

    public init() {
        let fm = FileManager.default
        if fm.fileExists(atPath: DecryptionBridge.defaultMakeMKVLibrary),
           DecryptionBridge.isArm64CompatibleIfPresent(atPath: DecryptionBridge.defaultMakeMKVLibrary) {
            self.decryptionBackend = .makeMKV
        } else if let aacsPath = EnvironmentDoctor.resolveHomebrewPath(relativePath: "lib/libaacs.dylib"),
                  DecryptionBridge.isArm64CompatibleIfPresent(atPath: aacsPath) {
            self.decryptionBackend = .libaacs
        } else {
            self.decryptionBackend = .none
        }

        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let bookmarkURL = appSupport
            .appendingPathComponent("MacBluRayPlayer", isDirectory: true)
            .appendingPathComponent("bookmarks.json")
        self.bookmarkStore = DiscBookmarkStore(storageURL: bookmarkURL)
        self.engine.bluRayRegion = self.bluRayRegion

        driveMonitor.$drives
            .sink { [weak self] drives in
                guard let self else { return }
                self.syncToolsDriveSelection(for: drives)
                self.objectWillChange.send()
            }
            .store(in: &cancellables)

        // Forward low-frequency playback states needed by MacBluRayPlayerApp CommandMenu items
        // without forwarding 60Hz time-pos ticks.
        engine.$isPaused
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        engine.$isDiscMenuActive
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true
        driveMonitor.start()
        refreshDiagnostics()
    }

    public func shutdown() {
        inspectionTask?.cancel()
        inspectionTask = nil
        ripManager.cancelCurrentJob()
        burnManager.shutdown()
        saveCurrentBookmark()
        engine.shutdown()
        driveMonitor.stop()
        hasStarted = false
    }

    public func currentDecryptionBridge() -> DecryptionBridge {
        let resolvedAACS = EnvironmentDoctor.resolveHomebrewPath(relativePath: "lib/libaacs.dylib")
            ?? DecryptionBridge.defaultHomebrewAACS
        let resolvedBDPlus = EnvironmentDoctor.resolveHomebrewPath(relativePath: "lib/libbdplus.dylib")
        return DecryptionBridge(
            backend: decryptionBackend,
            makeMKVLibraryPath: DecryptionBridge.defaultMakeMKVLibrary,
            homebrewAACSPath: resolvedAACS,
            homebrewBDPlusPath: resolvedBDPlus
        )
    }

    // MARK: - Tools Workbench Drive Binding

    /// Keeps `toolsSelectedDriveID` and `toolsRipDiscIndex` consistent whenever drives attach/detach.
    public func syncToolsDriveSelection(for drives: [OpticalDrive]) {
        if drives.isEmpty {
            toolsSelectedDriveID = ""
            toolsRipDiscIndex = 0
            return
        }
        if !drives.contains(where: { $0.id == toolsSelectedDriveID }) {
            toolsSelectedDriveID = drives[0].id
        }
        syncToolsRipIndex(forDriveID: toolsSelectedDriveID, drives: drives)
    }

    /// Maps a selected physical optical drive to its corresponding MakeMKV `disc:<index>`.
    public func syncToolsRipIndex(forDriveID driveID: String, drives: [OpticalDrive]? = nil) {
        let list = drives ?? driveMonitor.drives
        guard let idx = list.firstIndex(where: { $0.id == driveID }) else { return }
        let drive = list[idx]
        let wholeBSD = OpticalDriveMonitor.wholeDiskBSDName(from: drive.bsdName)
        if let probed = diagnosticReport?.makeMKVProbe?.drives.first(where: {
            OpticalDriveMonitor.wholeDiskBSDName(from: $0.devicePath) == wholeBSD
        }) {
            if toolsRipDiscIndex != probed.driveIndex {
                toolsRipDiscIndex = probed.driveIndex
            }
            return
        }
        if toolsRipDiscIndex != idx {
            toolsRipDiscIndex = idx
        }
    }

    /// Maps a user-adjusted MakeMKV `disc:<index>` back to the matching `OpticalDrive.id` so the
    /// `DriveSessionCoordinator` lease always locks the same physical drive being ripped.
    public func syncToolsDriveID(forRipDiscIndex discIndex: Int) {
        let list = driveMonitor.drives
        guard !list.isEmpty else { return }
        if let probed = diagnosticReport?.makeMKVProbe?.drives.first(where: { $0.driveIndex == discIndex }) {
            let probedBSD = OpticalDriveMonitor.wholeDiskBSDName(from: probed.devicePath)
            if let matchedDrive = list.first(where: { OpticalDriveMonitor.wholeDiskBSDName(from: $0.bsdName) == probedBSD }) {
                if toolsSelectedDriveID != matchedDrive.id {
                    toolsSelectedDriveID = matchedDrive.id
                }
                return
            }
        }
        if discIndex >= 0 && discIndex < list.count {
            let targetID = list[discIndex].id
            if toolsSelectedDriveID != targetID {
                toolsSelectedDriveID = targetID
            }
        }
    }

    // MARK: - Diagnostics

    /// Runs fast baseline diagnostics at startup. Never overwrites an already-populated deep diagnostic report.
    public func refreshDiagnostics() {
        mpvProbePassed = MPVRuntimeProbe.verifyHandleLifecycle()
        guard diagnosticReport == nil else { return }
        diagnostics = EnvironmentDoctor().runBaselineChecks(drives: driveMonitor.drives)
    }

    public func runFullDiagnostics(includeMakeMKVProbe: Bool = true) {
        guard !isRunningDeepDiagnostics else { return }
        isRunningDeepDiagnostics = true

        let currentDrives = driveMonitor.drives
        let opticalBusy = ripManager.isRunning || burnManager.isRunning
        let shouldRunMakeMKVProbe = includeMakeMKVProbe && !opticalBusy
        let priorReport = diagnosticReport

        Task {
            let rawReport = await EnvironmentDoctor().runFullDiagnostics(
                drives: currentDrives,
                runMakeMKVProbe: shouldRunMakeMKVProbe
            )

            let finalReport: EnvironmentDiagnosticReport
            if !shouldRunMakeMKVProbe, let preservedProbe = priorReport?.makeMKVProbe {
                finalReport = Self.mergingPreservedMakeMKVProbe(
                    preservedProbe,
                    priorItems: priorReport?.items ?? [],
                    into: rawReport
                )
            } else if includeMakeMKVProbe && opticalBusy {
                var items = rawReport.items
                items.append(
                    DiagnosticItem(
                        id: "makemkv-probe-skipped",
                        title: "MakeMKV 光驱深度探测已跳过",
                        severity: .info,
                        summary: "当前存在正在运行的翻录或刻录任务，已跳过光学设备探测以避免干扰作业。"
                    )
                )
                finalReport = EnvironmentDiagnosticReport(
                    generatedAt: rawReport.generatedAt,
                    capabilities: rawReport.capabilities,
                    items: items,
                    keyDBStatus: rawReport.keyDBStatus,
                    makeMKVProbe: rawReport.makeMKVProbe
                )
            } else {
                finalReport = rawReport
            }

            self.diagnosticReport = finalReport
            self.diagnostics = finalReport.items
            self.mpvProbePassed = MPVRuntimeProbe.verifyHandleLifecycle()
            self.isRunningDeepDiagnostics = false
            self.syncToolsRipIndex(forDriveID: self.toolsSelectedDriveID)
        }
    }

    private static func mergingPreservedMakeMKVProbe(
        _ preservedProbe: MakeMKVProbeReport,
        priorItems: [DiagnosticItem],
        into baseReport: EnvironmentDiagnosticReport
    ) -> EnvironmentDiagnosticReport {
        var items = baseReport.items
        let preservedProbeItems = priorItems.filter {
            $0.id == "makemkv-probe" || $0.id.hasPrefix("makemkv-drv-")
        }
        let existingIDs = Set(items.map(\.id))
        let toInsert = preservedProbeItems.filter { !existingIDs.contains($0.id) }
        if !toInsert.isEmpty {
            if let insertIdx = items.firstIndex(where: { $0.id == "bdj-java" }) {
                items.insert(contentsOf: toInsert, at: insertIdx)
            } else {
                items.append(contentsOf: toInsert)
            }
        }

        let makeMKVLibOK = items.first(where: { $0.id == "makemkv" })?.severity == .ok
        let makeMKVActiveOK = EnvironmentDoctor.isMakeMKVActiveReady(
            libraryOK: makeMKVLibOK,
            probe: preservedProbe
        )
        if let keyDBIdx = items.firstIndex(where: { $0.id == "keydb" }) {
            items[keyDBIdx] = EnvironmentDoctor.evaluateKeyDBStatus(
                baseReport.keyDBStatus,
                makeMKVReady: makeMKVActiveOK
            )
        }

        let libaacsOK = items.first(where: { $0.id == "libaacs" })?.severity == .ok
        let updatedCapabilities = baseReport.capabilities.map { cap -> CapabilityReadiness in
            if cap.id == "cap-bd" {
                if makeMKVActiveOK {
                    return CapabilityReadiness(id: "cap-bd", title: "1080p 商业蓝光", severity: .ok, statusText: "就绪 (MakeMKV)")
                } else if libaacsOK && baseReport.keyDBStatus.hasUsableKeys {
                    return CapabilityReadiness(id: "cap-bd", title: "1080p 商业蓝光", severity: .warning, statusText: "仅 AACS 1.x (KEYDB)")
                } else {
                    return CapabilityReadiness(id: "cap-bd", title: "1080p 商业蓝光", severity: .error, statusText: "需配置 MakeMKV 或 KEYDB")
                }
            }
            if cap.id == "cap-uhd" {
                if makeMKVActiveOK {
                    let anyEnabled = preservedProbe.drives.contains(where: { $0.libreDriveStatus == .enabled })
                    let anyDisabledOnly = !preservedProbe.drives.isEmpty && preservedProbe.drives.allSatisfy { $0.libreDriveStatus == .disabled }
                    if anyEnabled {
                        return CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .ok, statusText: "LibreDrive 已就绪")
                    } else if anyDisabledOnly {
                        return CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .error, statusText: "光驱不支持 LibreDrive")
                    } else {
                        return CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .warning, statusText: "待插盘验证 LibreDrive")
                    }
                } else {
                    return CapabilityReadiness(id: "cap-uhd", title: "4K UHD 蓝光", severity: .error, statusText: "需有效 MakeMKV + LibreDrive")
                }
            }
            return cap
        }

        return EnvironmentDiagnosticReport(
            generatedAt: baseReport.generatedAt,
            capabilities: updatedCapabilities,
            items: items,
            keyDBStatus: baseReport.keyDBStatus,
            makeMKVProbe: preservedProbe
        )
    }

    public func importKeyDBPanel() {
        Task {
            let panel = NSOpenPanel()
            panel.title = "选择自备的 KEYDB.cfg 文件（AACS 1.x）"
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [
                UTType(filenameExtension: "cfg") ?? .plainText,
                .plainText
            ]
            guard let url = await presentOpenPanel(panel) else { return }
            do {
                let status = try KeyDBInspector.importKeyDB(from: url)
                alertMessage = "已导入 KEYDB.cfg（含 \(status.discEntryCount) 条碟片密钥 / \(status.processingKeyCount) 条 PK）。"
                runFullDiagnostics(includeMakeMKVProbe: false)
            } catch {
                alertMessage = "导入 KEYDB.cfg 失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Source Inspection

    public func shouldInspectSelectedDrive(_ drive: OpticalDrive) -> Bool {
        activeDriveID != drive.id || (currentInspection == nil && !isInspecting)
    }

    public func inspectDrive(_ drive: OpticalDrive) {
        guard let mountPath = drive.mountPath else {
            alertMessage = "Drive '\(drive.displayTitle)' has no mounted volume yet."
            return
        }
        selectedDestination = .drive(drive.id)
        activeDriveID = drive.id
        inspect(url: URL(fileURLWithPath: mountPath, isDirectory: true), driveID: drive.id)
    }

    public func inspectLocalURL(_ url: URL) {
        selectedDestination = .localSource
        activeDriveID = nil
        inspect(url: url, driveID: nil)
    }

    private func inspect(url: URL, driveID: String?) {
        let previousTask = inspectionTask
        previousTask?.cancel()

        let token = UUID()
        activeInspectionToken = token
        isInspecting = true
        currentInspection = nil
        activeBookmark = nil
        activePlaylist = nil
        inspectionHint = decryptionBackend == .makeMKV
            ? "正在解析光盘结构（MakeMKV 首次解密握手可能需要 5–15 秒）…"
            : "正在解析光盘结构与播放列表…"

        let inspector = DiscInspector(
            decryptionBridge: currentDecryptionBridge(),
            region: bluRayRegion
        )

        inspectionTask = Task { [weak self] in
            // Wait for any previous inspection to finish releasing its `.inspecting` lease
            // so rapid double-taps never trigger self-inflicted `driveBusy`.
            if let previousTask {
                await previousTask.value
            }
            guard let self else { return }
            defer {
                if self.activeInspectionToken == token {
                    self.isInspecting = false
                    self.inspectionHint = ""
                }
            }
            guard !Task.isCancelled else { return }

            await self.stopPlaybackAndReleaseLease()
            guard !Task.isCancelled else { return }

            var lease: DriveLease?
            if let driveID {
                do {
                    lease = try await self.sessionCoordinator.acquire(driveID: driveID, role: .inspecting)
                } catch {
                    if !Task.isCancelled {
                        self.alertMessage = error.localizedDescription
                    }
                    return
                }
            }

            let result = await inspector.inspect(sourceURL: url)

            if let lease {
                await self.sessionCoordinator.release(lease)
            }

            guard !Task.isCancelled else { return }
            self.currentInspection = result
            if let discID = result.discID {
                self.activeBookmark = self.bookmarkStore.load(discID: discID)
            }
        }
    }

    // MARK: - Playback Lifecycle

    public func playTitle(_ title: PlaylistTitle, resumeFromBookmark: Bool = false) {
        guard let inspection = currentInspection else { return }

        Task {
            do {
                try await acquirePlayLeaseIfNeeded()
            } catch {
                alertMessage = error.localizedDescription
                return
            }

            engine.decryptionBridge = currentDecryptionBridge()
            engine.bluRayRegion = bluRayRegion
            activePlaylist = title

            // Automatically default to BWDIF Auto for interlaced Japanese concerts/DVDs.
            if title.isInterlaced && engine.deinterlaceMode == .off {
                engine.deinterlaceMode = .auto
            }

            // Queue resume bookmark deterministically for MPV_EVENT_FILE_LOADED (no arbitrary sleep).
            if resumeFromBookmark, let bookmark = activeBookmark, bookmark.playlistID == title.playlistID {
                engine.setPendingResume(bookmark)
            } else {
                engine.setPendingResume(nil)
            }

            do {
                switch inspection.mediaType {
                case .dvdVideo:
                    let dvdDevicePath = resolvedDVDDevicePath(for: inspection)
                    try engine.loadDVD(discPath: dvdDevicePath, titleID: title.id)
                case .uhdBluRay, .bluRay:
                    try engine.loadBluRayPlaylist(
                        playlistID: title.playlistID,
                        discPath: inspection.sourceURL.path
                    )
                default:
                    try engine.loadFile(url: inspection.sourceURL)
                }

                isShowingPlayer = true
            } catch {
                engine.setPendingResume(nil)
                alertMessage = error.localizedDescription
                await releasePlayLeaseIfNeeded()
            }
        }
    }

    public func playMenuMode() {
        guard let inspection = currentInspection else { return }
        Task {
            do {
                try await acquirePlayLeaseIfNeeded()
            } catch {
                alertMessage = error.localizedDescription
                return
            }

            // Clear activePlaylist and pending resume so stopping after >5s in Menu Mode
            // never overwrites a prior title's bookmark.
            activePlaylist = nil
            engine.setPendingResume(nil)
            engine.decryptionBridge = currentDecryptionBridge()
            engine.bluRayRegion = bluRayRegion

            do {
                try engine.loadBluRayMenu(discPath: inspection.sourceURL.path)
                isShowingPlayer = true
            } catch {
                alertMessage = error.localizedDescription
                await releasePlayLeaseIfNeeded()
            }
        }
    }

    public func playDirectMediaFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ext == "iso" || url.hasDirectoryPath {
            inspectLocalURL(url)
            return
        }

        Task {
            await stopPlaybackAndReleaseLease()
            activeDriveID = nil
            currentInspection = nil
            activePlaylist = nil
            activeBookmark = nil

            engine.decryptionBridge = currentDecryptionBridge()
            engine.bluRayRegion = bluRayRegion
            engine.setPendingResume(nil)
            do {
                try engine.loadFile(url: url)
                isShowingPlayer = true
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    public func stopPlayback() {
        saveCurrentBookmark()
        engine.stop()
        isShowingPlayer = false
        Task {
            await releasePlayLeaseIfNeeded()
        }
    }

    /// Stops playback and awaits release of the active `DriveLease` before returning,
    /// preventing race conditions when handing off an optical drive to ripping, burning, or eject.
    public func stopPlaybackAndReleaseLease() async {
        saveCurrentBookmark()
        engine.stop()
        isShowingPlayer = false
        await releasePlayLeaseIfNeeded()
    }

    public func saveCurrentBookmark() {
        guard let inspection = currentInspection,
              let discID = inspection.discID,
              let playlist = activePlaylist,
              engine.currentTime > 5 else {
            return
        }

        let bookmark = DiscBookmark(
            discID: discID,
            playlistID: playlist.playlistID,
            positionSeconds: engine.currentTime,
            audioTrackID: engine.selectedAudioTrackID > 0 ? engine.selectedAudioTrackID : nil,
            subtitleTrackID: engine.selectedSubtitleTrackID > 0 ? engine.selectedSubtitleTrackID : nil,
            subtitleDelaySeconds: engine.subtitleDelaySeconds
        )
        try? bookmarkStore.save(bookmark)
        activeBookmark = bookmark
    }

    public func ejectDrive(_ drive: OpticalDrive) {
        Task {
            let pendingInspect = inspectionTask
            pendingInspect?.cancel()
            await pendingInspect?.value

            if activeDriveID == drive.id || activeLease?.driveID == drive.id {
                await stopPlaybackAndReleaseLease()
            }

            let ejectLease: DriveLease
            do {
                ejectLease = try await sessionCoordinator.acquire(driveID: drive.id, role: .inspecting)
            } catch {
                alertMessage = "无法退盘：\(error.localizedDescription)"
                return
            }

            if activeDriveID == drive.id {
                activeDriveID = nil
                currentInspection = nil
                activePlaylist = nil
                activeBookmark = nil
            }

            do {
                try await driveMonitor.eject(bsdName: drive.bsdName)
            } catch {
                alertMessage = "Failed to eject \(drive.displayTitle): \(error.localizedDescription)"
            }

            await sessionCoordinator.release(ejectLease)
        }
    }

    // MARK: - Async File Pickers (Non-blocking panel.begin)

    @MainActor
    public func presentOpenPanel(_ panel: NSOpenPanel) async -> URL? {
        await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    @MainActor
    public func presentSavePanel(_ panel: NSSavePanel) async -> URL? {
        await withCheckedContinuation { continuation in
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    public func openLocalSourcePanel() {
        Task {
            let panel = NSOpenPanel()
            panel.title = "Open Blu-ray / BDMV / VIDEO_TS Folder or ISO / Video File"
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            if let url = await presentOpenPanel(panel) {
                playDirectMediaFile(url)
            }
        }
    }

    public func openExternalSubtitlePanel() {
        Task {
            let panel = NSOpenPanel()
            panel.title = "Load External Subtitle (.ass / .srt / .sup)"
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [
                UTType(filenameExtension: "ass") ?? .plainText,
                UTType(filenameExtension: "ssa") ?? .plainText,
                UTType(filenameExtension: "srt") ?? .plainText,
                UTType(filenameExtension: "sup") ?? .data,
                UTType(filenameExtension: "vtt") ?? .plainText
            ]
            if let url = await presentOpenPanel(panel) {
                engine.addExternalSubtitle(url: url)
            }
        }
    }

    private func resolvedDVDDevicePath(for inspection: DiscInspectionResult) -> String {
        if let driveID = activeDriveID,
           let drive = driveMonitor.drives.first(where: { $0.id == driveID }) {
            let wholeBSD = OpticalDriveMonitor.wholeDiskBSDName(from: drive.bsdName)
            return "/dev/r\(wholeBSD)"
        }
        return inspection.sourceURL.path
    }

    private func acquirePlayLeaseIfNeeded() async throws {
        guard let driveID = activeDriveID, activeLease == nil else { return }
        activeLease = try await sessionCoordinator.acquire(driveID: driveID, role: .playing)
    }

    private func releasePlayLeaseIfNeeded() async {
        guard let lease = activeLease else { return }
        // Clear activeLease BEFORE awaiting release so concurrent playTitle/playMenuMode
        // cannot have its newly acquired lease wiped to nil.
        activeLease = nil
        await sessionCoordinator.release(lease)
    }
}
