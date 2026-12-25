import AppKit
import Foundation
import IOKit.pwr_mgt
import MediaPlayer

/// Prevents macOS display sleep during active video playback using `IOPMAssertion`.
@MainActor
public final class SleepAssertionManager {
    private var assertionID: IOPMAssertionID = 0
    private var isHoldingAssertion = false

    public init() {}

    deinit {
        if isHoldingAssertion {
            IOPMAssertionRelease(assertionID)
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

    public init() {}

    public func attach(to engine: MPVEngine) {
        self.engine = engine
        guard !isRegistered else { return }
        isRegistered = true

        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.resume() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.togglePause() }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.nextChapter() }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.engine?.previousChapter() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let target = posEvent.positionTime
            Task { @MainActor in self?.engine?.seek(to: target) }
            return .success
        }
    }

    public func updateMetadata(
        title: String,
        elapsed: Double,
        duration: Double,
        rate: Double,
        isActive: Bool
    ) {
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

/// Applies or clears macOS window floating (always-on-top) level on the key playback window.
@MainActor
public enum WindowLevelController {
    public static func setAlwaysOnTop(_ enabled: Bool) {
        let targetWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first
        targetWindow?.level = enabled ? .floating : .normal
    }
}
