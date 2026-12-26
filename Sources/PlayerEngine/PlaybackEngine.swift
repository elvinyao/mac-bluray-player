import CLibMPV
import DiscCore
import Foundation

/// Interactive Blu-ray / DVD menu navigation commands supported natively by `mpv 0.42.0+` (`discnav`).
public enum DiscNavAction: String, Sendable, Equatable, CaseIterable {
    case up
    case down
    case left
    case right
    case select
    case menu
    case popup
    case mouseClick = "mouse-click"
    case mouseMove = "mouse-move"

    /// Backwards-compatible alias for `mouseClick`.
    public static let mouse: DiscNavAction = .mouseClick
}

/// Detected video transfer curve from `libmpv`'s `video-params/gamma`.
public enum HDRTransferMode: String, Sendable, Codable, Equatable {
    case sdr = "SDR"
    case pq = "HDR10 / PQ"
    case hlg = "HLG"

    public var isHDR: Bool {
        self == .pq || self == .hlg
    }

    public static func fromMPVGamma(_ gamma: String?) -> HDRTransferMode {
        guard let lower = gamma?.lowercased() else { return .sdr }
        if lower == "pq" || lower == "smpte2084" || lower == "st2084" {
            return .pq
        }
        if lower == "hlg" || lower == "arib-std-b67" {
            return .hlg
        }
        return .sdr
    }
}

/// High-level playback engine abstraction unified on `libmpv 0.42+` for both
/// Title Mode (`bd://mpls/<playlist_id>`) and Menu Mode (`bd://menu`).
@MainActor
public protocol PlaybackEngine: AnyObject {
    var mode: PlaybackMode { get }
    var deinterlaceMode: DeinterlaceMode { get set }

    func loadBluRayPlaylist(playlistID: Int, discPath: String) throws
    func loadBluRayMenu(discPath: String) throws
    func loadDVD(discPath: String, titleID: Int?) throws
    func loadFile(url: URL) throws
    func sendDiscNav(_ action: DiscNavAction)
    func pause()
    func resume()
    func togglePause()
    func stop()
}

public extension PlaybackEngine {
    func loadDVD(discPath: String) throws {
        try loadDVD(discPath: discPath, titleID: nil)
    }
}

/// Reason a stream ended in `libmpv` (`mpv_end_file_reason`), mapped to a Swift-native enum.
public enum MPVEndFileReason: Sendable, Equatable {
    case eof
    case stop
    case quit
    case error
    case redirect
    case unknown

    internal init(mpvReason: mpv_end_file_reason) {
        switch mpvReason {
        case MPV_END_FILE_REASON_EOF:
            self = .eof
        case MPV_END_FILE_REASON_STOP:
            self = .stop
        case MPV_END_FILE_REASON_QUIT:
            self = .quit
        case MPV_END_FILE_REASON_ERROR:
            self = .error
        case MPV_END_FILE_REASON_REDIRECT:
            self = .redirect
        default:
            self = .unknown
        }
    }
}

/// Pure, unit-testable `libmpv` configuration helpers encoding verified macOS Apple Silicon rules.
public enum MPVPlaybackConfigBuilder {
    /// Combined URL form when passing disc path inline.
    public static func bluRayTitleURL(playlistID: Int, discPath: String) -> String {
        "bd://mpls/\(playlistID)/\(discPath)"
    }

    /// Preferred URL form paired with `mpv_set_option_string(mpv, "bluray-device", discPath)`,
    /// which safely supports spaces and Japanese Unicode characters in `/Volumes/...` names.
    public static func bluRayPlaylistTarget(playlistID: Int) -> String {
        "bd://mpls/\(playlistID)"
    }

    /// Interactive HDMV / BD-J menu URL supported natively by `mpv 0.42.0+`.
    public static func bluRayMenuURL(discPath: String) -> String {
        "bd://menu/\(discPath)"
    }

    /// Preferred menu target paired with `bluray-device`.
    public static func bluRayMenuTarget() -> String {
        "bd://menu"
    }

    /// Preferred DVD target paired with `dvd-device`, addressing a specific 1-based title when provided.
    public static func dvdTarget(titleID: Int? = nil) -> String {
        if let titleID, titleID > 0 {
            return "dvd://\(titleID)"
        }
        return "dvd://"
    }

    /// Maps `BluRayRegion` to `mpv`'s `--bluray-region=<auto|a|b|c>` option value.
    public static func bluRayRegionOptionValue(for region: BluRayRegion) -> String {
        region.rawValue.lowercased()
    }

    /// macOS `VideoToolbox` zero-copy has no hardware deinterlacer and silently skips `bwdif`/`IVTC`.
    /// Stay on zero-copy `videotoolbox` for progressive video in `.off` / `.auto` mode (e.g. 4K UHD),
    /// and switch to `videotoolbox-copy` only when interlaced frames are detected or an explicit
    /// software filter (`bob60p` / `ivtc24p`) is requested.
    public static func resolvedHardwareDecoder(
        isInterlaced: Bool,
        deinterlaceMode: DeinterlaceMode
    ) -> String {
        if isInterlaced || deinterlaceMode == .bob60p || deinterlaceMode == .ivtc24p {
            return "videotoolbox-copy"
        }
        return "videotoolbox"
    }

    /// Returns the `deinterlace` and `vf` mpv option values for each Japanese-disc preset.
    public static func deinterlaceOptions(for mode: DeinterlaceMode) -> (deinterlace: String, vf: String) {
        switch mode {
        case .off:
            return (deinterlace: "no", vf: "")
        case .auto:
            return (deinterlace: "auto", vf: "")
        case .bob60p:
            // Ideal for 1080i / 480i Japanese live concerts (outputs 59.94p smooth motion).
            return (deinterlace: "yes", vf: "")
        case .ivtc24p:
            // Inverse telecine for 29.97i -> 23.976p telecined Japanese anime DVDs / BDs.
            return (deinterlace: "no", vf: "lavfi=[fieldmatch,bwdif=deint=interlaced,decimate]")
        }
    }

    /// Returns whether `--target-colorspace-hint` should be enabled.
    /// Must stay OFF for SDR content (and whenever the active renderer does not support native Metal EDR,
    /// e.g. SDR `vo=libmpv` OpenGL) to avoid un-tonemapped HDR output or 2.4 gamma shadow crush.
    public static func shouldEnableTargetColorspaceHint(
        isHDRTransfer: Bool,
        supportsNativeMetalEDR: Bool = true
    ) -> Bool {
        isHDRTransfer && supportsNativeMetalEDR
    }

    /// Clears queued resume bookmarks only on playback error or natural EOF,
    /// never on `MPV_END_FILE_REASON_STOP` / `MPV_END_FILE_REASON_REDIRECT` emitted by `loadfile ... replace`.
    public static func shouldClearPendingResume(for reason: MPVEndFileReason) -> Bool {
        reason == .error || reason == .eof
    }

    /// Clamps HDR PGS/ASS subtitle peak luminance (nits) to a safe Apple XDR range (10...1000).
    public static func clampedSubtitleHDRPeak(_ nits: Double) -> Int {
        Int(min(max(nits.rounded(), 10), 1000))
    }

    /// Formats a `discnav` command argument list for `mpv 0.42+`.
    public static func discNavCommand(for action: DiscNavAction) -> [String] {
        ["discnav", action.rawValue]
    }
}

/// Smoke-tests dynamic linkage and lifecycle of `libmpv` in CI and diagnostics.
public enum MPVRuntimeProbe {
    /// Creates and immediately terminates an uninitialized `mpv_handle` to verify runtime linkage.
    public static func verifyHandleLifecycle() -> Bool {
        guard let handle = mpv_create() else {
            return false
        }
        mpv_terminate_destroy(handle)
        return true
    }
}
