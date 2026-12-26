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
    @Published public var bluRayRegion: BluRayRegion = .regionA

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
    private var hasStarted = false
    private var cancellables: Set<AnyCancellable> = []

    public init() {
        let fm = FileManager.default
        if fm.fileExists(atPath: DecryptionBridge.defaultMakeMKVLibrary) {
            self.decryptionBackend = .makeMKV
        } else if fm.fileExists(atPath: DecryptionBridge.defaultHomebrewAACS) {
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

        driveMonitor.$drives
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
        burnManager.cancelCurrentJob()
        saveCurrentBookmark()
        engine.shutdown()
        driveMonitor.stop()
        hasStarted = false
    }

    public func currentDecryptionBridge() -> DecryptionBridge {
        DecryptionBridge(backend: decryptionBackend)
    }

    public func refreshDiagnostics() {
        diagnostics = EnvironmentDoctor().runBaselineChecks(drives: driveMonitor.drives)
        mpvProbePassed = MPVRuntimeProbe.verifyHandleLifecycle()
    }

    public func runFullDiagnostics(includeMakeMKVProbe: Bool = true) {
        guard !isRunningDeepDiagnostics else { return }
        isRunningDeepDiagnostics = true
        let currentDrives = driveMonitor.drives

        Task {
            let report = await EnvironmentDoctor().runFullDiagnostics(
                drives: currentDrives,
                runMakeMKVProbe: includeMakeMKVProbe
            )
            self.diagnosticReport = report
            self.diagnostics = report.items
            self.mpvProbePassed = MPVRuntimeProbe.verifyHandleLifecycle()
            self.isRunningDeepDiagnostics = false
        }
    }

    public func importKeyDBPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择自备的 KEYDB.cfg 文件（AACS 1.x）"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "cfg") ?? .plainText,
            .plainText
        ]
        if panel.runModal() == .OK, let url = panel.url {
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
        inspectionTask?.cancel()
        isInspecting = true
        currentInspection = nil
        activeBookmark = nil
        inspectionHint = decryptionBackend == .makeMKV
            ? "正在解析光盘结构（MakeMKV 首次解密握手可能需要 5–15 秒）…"
            : "正在解析光盘结构与播放列表…"

        let inspector = DiscInspector(
            decryptionBridge: currentDecryptionBridge(),
            region: bluRayRegion
        )

        inspectionTask = Task { [weak self] in
            guard let self else { return }
            await self.stopPlaybackAndReleaseLease()
            guard !Task.isCancelled else { return }

            var lease: DriveLease?
            if let driveID {
                do {
                    lease = try await self.sessionCoordinator.acquire(driveID: driveID, role: .inspecting)
                } catch {
                    if !Task.isCancelled {
                        self.isInspecting = false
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
            self.isInspecting = false
            self.inspectionHint = ""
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
                    try engine.loadDVD(discPath: inspection.sourceURL.path)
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

            engine.decryptionBridge = currentDecryptionBridge()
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
            engine.decryptionBridge = currentDecryptionBridge()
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
            if activeDriveID == drive.id {
                await stopPlaybackAndReleaseLease()
                currentInspection = nil
            }
            do {
                try await driveMonitor.eject(bsdName: drive.bsdName)
            } catch {
                alertMessage = "Failed to eject \(drive.displayTitle): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - File Pickers

    public func openLocalSourcePanel() {
        let panel = NSOpenPanel()
        panel.title = "Open Blu-ray / BDMV / VIDEO_TS Folder or ISO / Video File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            playDirectMediaFile(url)
        }
    }

    public func openExternalSubtitlePanel() {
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
        if panel.runModal() == .OK, let url = panel.url {
            engine.addExternalSubtitle(url: url)
        }
    }

    private func acquirePlayLeaseIfNeeded() async throws {
        guard let driveID = activeDriveID, activeLease == nil else { return }
        activeLease = try await sessionCoordinator.acquire(driveID: driveID, role: .playing)
    }

    private func releasePlayLeaseIfNeeded() async {
        if let lease = activeLease {
            await sessionCoordinator.release(lease)
            activeLease = nil
        }
    }
}
