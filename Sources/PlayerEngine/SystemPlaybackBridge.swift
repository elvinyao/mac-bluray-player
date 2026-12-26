import AppKit
import Foundation
import IOKit.pwr_mgt
import MediaPlayer

/// Prevents macOS display sleep during active video playback using `IOPMAssertion`.
@MainActor
public final class SleepAssertionManager {
    private nonisolated(unsafe) var assertionID: IOPMAssertionID = 0
    private nonisolated(unsafe) var isHoldingAssertion = false

    public init() {}

    deinit {
        if isHoldingAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isHoldingAssertion = false
        }
    }

    public func update(preventSleep: Bool) {
        if preventSleep && !isHoldingAssertion {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MacBluRayPlayer active video playback" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                assertionID = id
                isHoldingAssertion = true
            }
        } else if !preventSleep && isHoldingAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
            isHoldingAssertion = false
        }
    }
}

/// Bridges macOS hardware media keys (`MPRemoteCommandCenter`) and Control Center Now Playing info.
@MainActor
public final class NowPlayingBridge {
    private weak var engine: MPVEngine?
    private var isRegistered = false
    private var commandTargets: [(MPRemoteCommand, Any)] = []

    public init() {}

    public func attach(to engine: MPVEngine) {
        self.engine = engine
        guard !isRegistered else { return }
        isRegistered = true

        let center = MPRemoteCommandCenter.shared()

        let playToken = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.resume() }
            return .success
        }
        commandTargets.append((center.playCommand, playToken))

        let pauseToken = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.pause() }
            return .success
        }
        commandTargets.append((center.pauseCommand, pauseToken))

        let toggleToken = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.togglePause() }
            return .success
        }
        commandTargets.append((center.togglePlayPauseCommand, toggleToken))

        let nextToken = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.nextChapter() }
            return .success
        }
        commandTargets.append((center.nextTrackCommand, nextToken))

        let prevToken = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.previousChapter() }
            return .success
        }
        commandTargets.append((center.previousTrackCommand, prevToken))

        let seekToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let target = posEvent.positionTime
            Task { @MainActor in self?.engine?.seek(to: target) }
            return .success
        }
        commandTargets.append((center.changePlaybackPositionCommand, seekToken))

        // Keep media keys disabled while idle so we do not hijack other media apps.
        setCommandsEnabled(false)
    }

    public func setCommandsEnabled(_ enabled: Bool) {
        for (command, _) in commandTargets {
            command.isEnabled = enabled
        }
    }

    public func detach() {
        for (command, token) in commandTargets {
            command.isEnabled = false
            command.removeTarget(token)
        }
        commandTargets.removeAll()
        isRegistered = false
        engine = nil

        let infoCenter = MPNowPlayingInfoCenter.default()
        infoCenter.nowPlayingInfo = nil
        infoCenter.playbackState = .stopped
    }

    public func updateMetadata(
        title: String,
        elapsed: Double,
        duration: Double,
        rate: Double,
        isActive: Bool
    ) {
        setCommandsEnabled(isActive)

        let infoCenter = MPNowPlayingInfoCenter.default()
        guard isActive else {
            infoCenter.nowPlayingInfo = nil
            infoCenter.playbackState = .stopped
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title.isEmpty ? "MacBluRayPlayer" : title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, elapsed),
            MPNowPlayingInfoPropertyPlaybackRate: rate
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = rate > 0 ? .playing : .paused
    }
}

/// Applies or clears macOS window floating (always-on-top) level on the main playback window.
@MainActor
public enum WindowLevelController {
    public static func setAlwaysOnTop(_ enabled: Bool) {
        guard let app = NSApp else { return }
        let targetWindow = app.mainWindow
            ?? app.windows.first(where: { !($0 is NSPanel) && $0.canBecomeMain })
        targetWindow?.level = enabled ? .floating : .normal
    }
}
