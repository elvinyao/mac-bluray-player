import CLibMPV
import Combine
#if canImport(Darwin)
import Darwin
#endif
import DiscCore
import Foundation

/// Errors thrown by `MPVEngine` during initialization or media loading.
public enum MPVEngineError: Error, LocalizedError, Sendable {
    case handleCreationFailed
    case initializationFailed(code: Int32)
    case commandFailed(command: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .handleCreationFailed:
            return "Failed to create libmpv handle."
        case let .initializationFailed(code):
            return "libmpv initialization failed (error \(code))."
        case let .commandFailed(command, code):
            return "libmpv command '\(command)' failed (error \(code))."
        }
    }
}

/// Native macOS playback controller wrapping `libmpv 0.42+`.
/// Supports Blu-ray `bd://mpls/<id>`, native HDMV/BD-J `bd://menu` + `discnav`, DVD `dvd://`,
/// ISO images, and local files, with automatic `videotoolbox-copy` switching, conditional HDR
/// colorspace hint, PGS/ASS HDR peak brightness controls, sleep prevention, and macOS media keys.
@MainActor
public final class MPVEngine: ObservableObject, PlaybackEngine {
    @Published public private(set) var mode: PlaybackMode = .title
    @Published public private(set) var isReady: Bool = false
    @Published public private(set) var isActive: Bool = false
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var isDiscMenuActive: Bool = false
    @Published public private(set) var currentTime: Double = 0
    @Published public private(set) var duration: Double = 0
    @Published public private(set) var volume: Double = 100
    @Published public private(set) var isMuted: Bool = false
    @Published public private(set) var playbackSpeed: Double = 1.0

    @Published public private(set) var mediaTitle: String = ""
    @Published public private(set) var audioTracks: [MediaTrack] = []
    @Published public private(set) var subtitleTracks: [MediaTrack] = []
    @Published public private(set) var selectedAudioTrackID: Int = 0
    @Published public private(set) var selectedSubtitleTrackID: Int = 0
    @Published public private(set) var subtitleDelaySeconds: Double = 0
    @Published public private(set) var chapters: [ChapterMarker] = []
    @Published public private(set) var currentChapterIndex: Int = -1

    @Published public private(set) var isVideoInterlaced: Bool = false
    @Published public private(set) var activeHardwareDecoder: String = "videotoolbox"
    @Published public private(set) var videoResolution: String = ""
    @Published public private(set) var hdrTransferMode: HDRTransferMode = .sdr
    @Published public private(set) var estimatedFPS: Double = 0
    @Published public private(set) var videoBitrateKbps: Double = 0
    @Published public private(set) var menuExternalSubtitleWarning: Bool = false
    @Published public private(set) var lastError: String?
    /// Honestly reflects the active video output renderer (`vo=libmpv` OpenGL tone-maps HDR to SDR).
    @Published public private(set) var activeVideoOutput: String = "libmpv (OpenGL · SDR tone-mapped)"
    public let supportsNativeMetalEDR: Bool = false

    @Published public var showStatsOverlay: Bool = false
    @Published public var isAlwaysOnTop: Bool = false {
        didSet {
            WindowLevelController.setAlwaysOnTop(isAlwaysOnTop)
        }
    }

    /// Peak luminance (nits) for PGS/VobSub bitmap subtitles (`--image-subs-hdr-peak`; applies under `vo=gpu-next`).
    @Published public var imageSubsHDRPeak: Double = 120 {
        didSet {
            applySubtitleHDRPeaks()
        }
    }

    /// Peak luminance (nits) for ASS/SRT text subtitles (`--sub-hdr-peak`; applies under `vo=gpu-next`).
    @Published public var subHDRPeak: Double = 140 {
        didSet {
            applySubtitleHDRPeaks()
        }
    }

    @Published public var deinterlaceMode: DeinterlaceMode = .auto {
        didSet {
            applyDeinterlaceAndHardwareDecoder()
        }
    }

    /// Software Blu-ray region code passed to `libmpv` (`--bluray-region=<a|b|c>`).
    @Published public var bluRayRegion: BluRayRegion = .regionA {
        didSet {
            applyBluRayRegion()
        }
    }

    public var decryptionBridge: DecryptionBridge = DecryptionBridge()
    public var bdjBridge: BDJEnvironmentBridge = BDJEnvironmentBridge()
    public var onBeforeShutdown: (() -> Void)? {
        didSet {
            cleanupDetachRenderContext = onBeforeShutdown
        }
    }

    /// Bookmark applied deterministically when `MPV_EVENT_FILE_LOADED` arrives.
    public private(set) var pendingResumeBookmark: DiscBookmark?

    /// Exposes the raw `mpv_handle` for `MPVOpenGLLayer` render context attachment.
    public private(set) var rawHandle: OpaquePointer?

    /// Monotonically incremented whenever a new `mpv_handle` is created or torn down.
    internal private(set) var handleGeneration: UInt64 = 0

    private static var hasConfiguredProcessDefaults = false
    private var activeRenderViewID: UUID?
    private nonisolated(unsafe) var cleanupHandle: OpaquePointer?
    private nonisolated(unsafe) var cleanupDetachRenderContext: (() -> Void)?
    private nonisolated(unsafe) var wakeupBoxPointer: UnsafeMutableRawPointer?
    private var lastMouseMoveTimestamp: TimeInterval = 0
    private var lastMouseMovePoint: (Int, Int) = (-1, -1)
    private let sleepManager = SleepAssertionManager()
    private let nowPlaying = NowPlayingBridge()

    private enum AsyncReplyTag: UInt64 {
        case loadCommand = 1001
    }

    private enum ObservedProperty: UInt64 {
        case timePos = 1
        case duration = 2
        case pause = 3
        case volume = 4
        case mute = 5
        case speed = 6
        case trackList = 7
        case chapterList = 8
        case chapter = 9
        case aid = 10
        case sid = 11
        case subDelay = 12
        case interlaced = 13
        case hwdecCurrent = 14
        case videoWidth = 15
        case videoHeight = 16
        case mediaTitle = 17
        case videoGamma = 18
        case estimatedFPS = 19
        case videoBitrate = 20
        case discMenuActive = 21
    }

    public init() {}

    deinit {
        if let handle = cleanupHandle {
            mpv_set_wakeup_callback(handle, nil, nil)
            if let detach = cleanupDetachRenderContext {
                cleanupDetachRenderContext = nil
                detach()
            }
            mpv_terminate_destroy(handle)
            cleanupHandle = nil
        }
        if let boxPtr = wakeupBoxPointer {
            let box = Unmanaged<EngineWakeupBox>.fromOpaque(boxPtr).takeRetainedValue()
            box.invalidate()
            wakeupBoxPointer = nil
        }
    }

    /// Registers a render view's detach hook for this engine, detaching any previously
    /// attached view first so only one `mpv_render_context` is active per `mpv_handle`.
    internal func registerRenderView(id: UUID, detach: @escaping () -> Void) {
        if let existingID = activeRenderViewID, existingID != id {
            let previousDetach = onBeforeShutdown
            activeRenderViewID = nil
            onBeforeShutdown = nil
            previousDetach?()
        }
        activeRenderViewID = id
        onBeforeShutdown = detach
    }

    /// Unregisters a render view's detach hook only if it is still the active owner.
    internal func unregisterRenderView(id: UUID) {
        guard activeRenderViewID == id else { return }
        activeRenderViewID = nil
        onBeforeShutdown = nil
    }

    /// Initializes the underlying `mpv_handle` once before playback begins.
    public func initializeIfNeeded() throws {
        guard rawHandle == nil else { return }

        #if canImport(Darwin)
        if !Self.hasConfiguredProcessDefaults {
            // libmpv strictly requires C numeric locale before mpv_initialize().
            setlocale(LC_NUMERIC, "C")
            // Prevent libmpv from hijacking the macOS Dock icon.
            if getenv("MPVBUNDLE") == nil {
                setenv("MPVBUNDLE", "true", 1)
            }
            Self.hasConfiguredProcessDefaults = true
        }
        #endif

        decryptionBridge.applyToProcess()
        bdjBridge.applyToProcess()

        guard let handle = mpv_create() else {
            throw MPVEngineError.handleCreationFailed
        }

        // Core macOS embedded playback defaults (`vo=libmpv` OpenGL CAOpenGLLayer).
        setOption(handle, "vo", "libmpv")
        setOption(handle, "hwdec", "videotoolbox")
        setOption(handle, "keep-open", "yes")
        setOption(handle, "sub-codepage", "auto")
        setOption(handle, "input-default-bindings", "no")
        setOption(handle, "input-vo-keyboard", "no")
        setOption(handle, "ytdl", "no")
        setOption(handle, "audio-client-name", "MacBluRayPlayer")
        setOption(handle, "osc", "no")
        setOption(handle, "osd-level", "1")
        setOption(handle, "screenshot-sw", "yes")
        setOption(handle, "target-colorspace-hint", "no")
        setOption(handle, "bluray-region", MPVPlaybackConfigBuilder.bluRayRegionOptionValue(for: bluRayRegion))

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            throw MPVEngineError.initializationFailed(code: initStatus)
        }

        self.handleGeneration &+= 1
        self.rawHandle = handle
        self.cleanupHandle = handle
        self.isReady = true
        nowPlaying.attach(to: self)
        registerPropertyObservers(handle)

        let box = EngineWakeupBox(engine: self)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        self.wakeupBoxPointer = boxPtr
        mpv_set_wakeup_callback(handle, mpvEngineWakeupCallback, boxPtr)
        applyDeinterlaceAndHardwareDecoder()
        applySubtitleHDRPeaks()
        applyHDRColorspaceHint()
    }

    /// Cleanly detaches render context, releases sleep assertion, and terminates `libmpv`.
    public func shutdown() {
        sleepManager.update(preventSleep: false)
        nowPlaying.detach()
        isAlwaysOnTop = false
        WindowLevelController.setAlwaysOnTop(false)
        pendingResumeBookmark = nil

        guard let handle = rawHandle else {
            resetPlaybackState()
            return
        }
        mpv_set_wakeup_callback(handle, nil, nil)
        let detach = onBeforeShutdown ?? cleanupDetachRenderContext
        activeRenderViewID = nil
        onBeforeShutdown = nil
        cleanupDetachRenderContext = nil
        detach?()

        rawHandle = nil
        cleanupHandle = nil
        handleGeneration &+= 1
        isReady = false
        resetPlaybackState()
        mpv_terminate_destroy(handle)

        // Safe to release only after mpv_terminate_destroy has stopped all mpv threads.
        if let boxPtr = wakeupBoxPointer {
            let box = Unmanaged<EngineWakeupBox>.fromOpaque(boxPtr).takeRetainedValue()
            box.invalidate()
            wakeupBoxPointer = nil
        }
    }

    /// Queues a bookmark to be applied deterministically once `MPV_EVENT_FILE_LOADED` fires.
    public func setPendingResume(_ bookmark: DiscBookmark?) {
        pendingResumeBookmark = bookmark
    }

    // MARK: - Media Loading

    public func loadBluRayPlaylist(playlistID: Int, discPath: String) throws {
        decryptionBridge.applyToProcess()
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .title
        isDiscMenuActive = false
        menuExternalSubtitleWarning = false
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyStringAsync(handle, "disc-menu", "no")
        applyBluRayRegion()
        setPropertyStringAsync(handle, "bluray-device", discPath)
        try enqueueLoadFile(handle, target: MPVPlaybackConfigBuilder.bluRayPlaylistTarget(playlistID: playlistID))
        syncSystemIntegrations()
    }

    public func loadBluRayMenu(discPath: String) throws {
        decryptionBridge.applyToProcess()
        bdjBridge.applyToProcess()
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        pendingResumeBookmark = nil
        mode = .menu
        menuExternalSubtitleWarning = false
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyStringAsync(handle, "disc-menu", "yes")
        applyBluRayRegion()
        setPropertyStringAsync(handle, "bluray-device", discPath)
        try enqueueLoadFile(handle, target: MPVPlaybackConfigBuilder.bluRayMenuTarget())
        syncSystemIntegrations()
    }

    public func loadDVD(discPath: String, titleID: Int? = nil) throws {
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .title
        isDiscMenuActive = false
        menuExternalSubtitleWarning = false
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyStringAsync(handle, "disc-menu", "no")
        setPropertyStringAsync(handle, "dvd-device", discPath)
        try enqueueLoadFile(handle, target: MPVPlaybackConfigBuilder.dvdTarget(titleID: titleID))
        syncSystemIntegrations()
    }

    public func loadFile(url: URL) throws {
        decryptionBridge.applyToProcess()
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .title
        isDiscMenuActive = false
        menuExternalSubtitleWarning = false
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyStringAsync(handle, "disc-menu", "no")
        try enqueueLoadFile(handle, target: url.path)
        syncSystemIntegrations()
    }

    private func enqueueLoadFile(_ handle: OpaquePointer, target: String) throws {
        let status = sendCommandAsync(
            handle,
            ["loadfile", target, "replace"],
            replyUserData: AsyncReplyTag.loadCommand.rawValue
        )
        if status < 0 {
            isLoading = false
            isActive = false
            syncSystemIntegrations()
            throw MPVEngineError.commandFailed(command: "loadfile", code: status)
        }
    }

    // MARK: - Interactive Menu Navigation (Phase 4 — mpv 0.42+ discnav)

    public func sendDiscNav(_ action: DiscNavAction) {
        guard let handle = rawHandle else { return }
        _ = sendCommandAsync(handle, MPVPlaybackConfigBuilder.discNavCommand(for: action))
    }

    /// Forwards mouse coordinates inside the player view when interacting with HDMV/BD-J/DVD menus.
    /// Throttled to ~60Hz and dispatched asynchronously so mouse motion never stalls `@MainActor`.
    public func handleMenuMouseMove(x: Int, y: Int) {
        guard (isDiscMenuActive || mode == .menu), let handle = rawHandle else { return }
        if lastMouseMovePoint == (x, y) { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMouseMoveTimestamp >= 0.016 else { return }
        lastMouseMoveTimestamp = now
        lastMouseMovePoint = (x, y)

        _ = sendCommandAsync(handle, ["mouse", "\(x)", "\(y)"])
        _ = sendCommandAsync(handle, MPVPlaybackConfigBuilder.discNavCommand(for: .mouseMove))
    }

    public func handleMenuMouseClick(x: Int, y: Int) {
        guard (isDiscMenuActive || mode == .menu), let handle = rawHandle else { return }
        _ = sendCommandAsync(handle, ["mouse", "\(x)", "\(y)"])
        _ = sendCommandAsync(handle, MPVPlaybackConfigBuilder.discNavCommand(for: .mouseClick))
    }

    // MARK: - Transport Controls

    public func pause() {
        guard let handle = rawHandle else { return }
        setPropertyFlagAsync(handle, "pause", true)
    }

    public func resume() {
        guard let handle = rawHandle else { return }
        setPropertyFlagAsync(handle, "pause", false)
    }

    public func togglePause() {
        if isPaused { resume() } else { pause() }
    }

    public func stop() {
        pendingResumeBookmark = nil
        if let handle = rawHandle {
            _ = sendCommandAsync(handle, ["stop"])
        }
        resetPlaybackState()
        isAlwaysOnTop = false
        WindowLevelController.setAlwaysOnTop(false)
        syncSystemIntegrations()
    }

    public func seek(to seconds: Double) {
        guard let handle = rawHandle else { return }
        let clamped = max(0, seconds)
        _ = sendCommandAsync(handle, ["seek", String(format: "%.3f", clamped), "absolute"])
        currentTime = clamped
        syncSystemIntegrations()
    }

    public func seekRelative(_ deltaSeconds: Double) {
        guard let handle = rawHandle else { return }
        _ = sendCommandAsync(handle, ["seek", String(format: "%.3f", deltaSeconds), "relative"])
        currentTime = max(0, currentTime + deltaSeconds)
        syncSystemIntegrations()
    }

    public func selectChapter(_ index: Int) {
        guard let handle = rawHandle, index >= 0 else { return }
        setPropertyInt64Async(handle, "chapter", Int64(index))
        syncSystemIntegrations()
    }

    public func previousChapter() {
        guard currentChapterIndex > 0 else {
            seek(to: 0)
            return
        }
        selectChapter(currentChapterIndex - 1)
    }

    public func nextChapter() {
        guard currentChapterIndex + 1 < chapters.count else { return }
        selectChapter(currentChapterIndex + 1)
    }

    public func setVolume(_ newVolume: Double) {
        guard let handle = rawHandle else { return }
        let clamped = min(max(newVolume, 0), 130)
        setPropertyDoubleAsync(handle, "volume", clamped)
    }

    public func toggleMute() {
        guard let handle = rawHandle else { return }
        setPropertyFlagAsync(handle, "mute", !isMuted)
    }

    public func setSpeed(_ speed: Double) {
        guard let handle = rawHandle else { return }
        let clamped = min(max(speed, 0.25), 4.0)
        setPropertyDoubleAsync(handle, "speed", clamped)
    }

    // MARK: - Tracks, External Subtitles & Deinterlace

    public func selectAudioTrack(_ trackID: Int) {
        guard let handle = rawHandle else { return }
        if trackID <= 0 {
            setPropertyStringAsync(handle, "aid", "no")
        } else {
            setPropertyStringAsync(handle, "aid", "\(trackID)")
        }
    }

    public func selectSubtitleTrack(_ trackID: Int) {
        guard let handle = rawHandle else { return }
        if trackID <= 0 {
            setPropertyStringAsync(handle, "sid", "no")
        } else {
            setPropertyStringAsync(handle, "sid", "\(trackID)")
        }
    }

    public func addExternalSubtitle(url: URL) {
        guard let handle = rawHandle else { return }
        // Warn about mpv#18481 external ASS timestamp rebasing desync in bd://menu mode.
        if mode == .menu {
            menuExternalSubtitleWarning = true
        }
        _ = sendCommandAsync(handle, ["sub-add", url.path, "select"])
    }

    public func adjustSubtitleDelay(by deltaSeconds: Double) {
        setSubtitleDelay(subtitleDelaySeconds + deltaSeconds)
    }

    public func setSubtitleDelay(_ seconds: Double) {
        guard let handle = rawHandle else { return }
        setPropertyDoubleAsync(handle, "sub-delay", seconds)
    }

    public func cycleDeinterlaceMode() {
        let all = DeinterlaceMode.allCases
        if let idx = all.firstIndex(of: deinterlaceMode) {
            deinterlaceMode = all[(idx + 1) % all.count]
        }
    }

    private func applyBluRayRegion() {
        guard let handle = rawHandle else { return }
        setPropertyStringAsync(handle, "bluray-region", MPVPlaybackConfigBuilder.bluRayRegionOptionValue(for: bluRayRegion))
    }

    private func applyDeinterlaceAndHardwareDecoder() {
        guard let handle = rawHandle else { return }
        let hwdec = MPVPlaybackConfigBuilder.resolvedHardwareDecoder(
            isInterlaced: isVideoInterlaced,
            deinterlaceMode: deinterlaceMode
        )
        let options = MPVPlaybackConfigBuilder.deinterlaceOptions(for: deinterlaceMode)
        setPropertyStringAsync(handle, "hwdec", hwdec)
        setPropertyStringAsync(handle, "deinterlace", options.deinterlace)
        setPropertyStringAsync(handle, "vf", options.vf)
    }

    private func applyHDRColorspaceHint() {
        guard let handle = rawHandle else { return }
        let enableHint = MPVPlaybackConfigBuilder.shouldEnableTargetColorspaceHint(
            isHDRTransfer: hdrTransferMode.isHDR,
            supportsNativeMetalEDR: supportsNativeMetalEDR
        )
        setPropertyStringAsync(handle, "target-colorspace-hint", enableHint ? "yes" : "no")
    }

    private func applySubtitleHDRPeaks() {
        guard let handle = rawHandle else { return }
        let pgsPeak = MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(imageSubsHDRPeak)
        let textPeak = MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(subHDRPeak)
        setPropertyStringAsync(handle, "image-subs-hdr-peak", "\(pgsPeak)")
        setPropertyStringAsync(handle, "sub-hdr-peak", "\(textPeak)")
    }

    private func resetPlaybackState() {
        isActive = false
        isLoading = false
        isPaused = false
        isDiscMenuActive = false
        menuExternalSubtitleWarning = false
        currentTime = 0
        duration = 0
        mediaTitle = ""
        chapters = []
        currentChapterIndex = -1
        audioTracks = []
        subtitleTracks = []
        selectedAudioTrackID = 0
        selectedSubtitleTrackID = 0
        isVideoInterlaced = false
        cachedVideoWidth = 0
        cachedVideoHeight = 0
        videoResolution = ""
        hdrTransferMode = .sdr
        estimatedFPS = 0
        videoBitrateKbps = 0
        lastError = nil
    }

    private func syncSystemIntegrations() {
        let activelyPlaying = isActive && !isPaused
        sleepManager.update(preventSleep: activelyPlaying)
        nowPlaying.updateMetadata(
            title: mediaTitle,
            elapsed: currentTime,
            duration: duration,
            rate: activelyPlaying ? playbackSpeed : 0,
            isActive: isActive
        )
    }

    // MARK: - Event Pumping & Property Observers

    private func registerPropertyObservers(_ handle: OpaquePointer) {
        mpv_observe_property(handle, ObservedProperty.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, ObservedProperty.volume.rawValue, "volume", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.mute.rawValue, "mute", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, ObservedProperty.speed.rawValue, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.trackList.rawValue, "track-list", MPV_FORMAT_STRING)
        mpv_observe_property(handle, ObservedProperty.chapterList.rawValue, "chapter-list", MPV_FORMAT_STRING)
        mpv_observe_property(handle, ObservedProperty.chapter.rawValue, "chapter", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.aid.rawValue, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.sid.rawValue, "sid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.subDelay.rawValue, "sub-delay", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.interlaced.rawValue, "video-frame-info/interlaced", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, ObservedProperty.hwdecCurrent.rawValue, "hwdec-current", MPV_FORMAT_STRING)
        mpv_observe_property(handle, ObservedProperty.videoWidth.rawValue, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.videoHeight.rawValue, "video-params/h", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.mediaTitle.rawValue, "media-title", MPV_FORMAT_STRING)
        mpv_observe_property(handle, ObservedProperty.videoGamma.rawValue, "video-params/gamma", MPV_FORMAT_STRING)
        mpv_observe_property(handle, ObservedProperty.estimatedFPS.rawValue, "estimated-vf-fps", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.videoBitrate.rawValue, "video-bitrate", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.discMenuActive.rawValue, "disc-menu-active", MPV_FORMAT_FLAG)
    }

    private var cachedVideoWidth: Int64 = 0
    private var cachedVideoHeight: Int64 = 0

    fileprivate func drainEventsOnMainActor() {
        while let handle = rawHandle {
            guard let eventPtr = mpv_wait_event(handle, 0) else { break }
            let event = eventPtr.pointee
            if event.event_id == MPV_EVENT_NONE {
                break
            }
            if event.event_id == MPV_EVENT_SHUTDOWN {
                isLoading = false
                isActive = false
                syncSystemIntegrations()
                break
            }

            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                isLoading = false
                _ = mpv_get_property_async(handle, ObservedProperty.trackList.rawValue, "track-list", MPV_FORMAT_STRING)
                _ = mpv_get_property_async(handle, ObservedProperty.chapterList.rawValue, "chapter-list", MPV_FORMAT_STRING)
                applyPendingResumeIfNeeded()
                syncSystemIntegrations()
            case MPV_EVENT_END_FILE:
                if let endPtr = event.data?.assumingMemoryBound(to: mpv_event_end_file.self) {
                    let reason = MPVEndFileReason(mpvReason: endPtr.pointee.reason)
                    if MPVPlaybackConfigBuilder.shouldClearPendingResume(for: reason) {
                        pendingResumeBookmark = nil
                    }
                    if reason == .error {
                        isLoading = false
                        isActive = false
                        let errCode = endPtr.pointee.error
                        let errCStr = mpv_error_string(errCode)
                        lastError = errCStr.map { String(cString: $0) } ?? "Playback error (\(errCode))"
                    } else if reason == .eof || reason == .quit {
                        isLoading = false
                    }
                }
                syncSystemIntegrations()
            case MPV_EVENT_COMMAND_REPLY:
                if event.reply_userdata == AsyncReplyTag.loadCommand.rawValue, event.error < 0 {
                    isLoading = false
                    isActive = false
                    pendingResumeBookmark = nil
                    let errCStr = mpv_error_string(event.error)
                    lastError = errCStr.map { String(cString: $0) } ?? "Failed to load media (error \(event.error))"
                    syncSystemIntegrations()
                }
            case MPV_EVENT_PROPERTY_CHANGE, MPV_EVENT_GET_PROPERTY_REPLY:
                if event.event_id == MPV_EVENT_GET_PROPERTY_REPLY && event.error < 0 {
                    continue
                }
                guard let propPtr = event.data?.assumingMemoryBound(to: mpv_event_property.self) else { continue }
                handlePropertyChange(
                    replyUserData: event.reply_userdata,
                    property: propPtr.pointee
                )
            default:
                break
            }
        }
    }

    private func applyPendingResumeIfNeeded() {
        guard let bookmark = pendingResumeBookmark else { return }
        pendingResumeBookmark = nil
        if bookmark.positionSeconds > 0 {
            seek(to: bookmark.positionSeconds)
        }
        if let aid = bookmark.audioTrackID {
            selectAudioTrack(aid)
        }
        if let sid = bookmark.subtitleTrackID {
            selectSubtitleTrack(sid)
        }
        if bookmark.subtitleDelaySeconds != 0 {
            setSubtitleDelay(bookmark.subtitleDelaySeconds)
        }
    }

    private func handlePropertyChange(
        replyUserData: UInt64,
        property: mpv_event_property
    ) {
        guard let observed = ObservedProperty(rawValue: replyUserData) else { return }

        switch observed {
        case .timePos:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                currentTime = ptr.pointee
            } else if property.format == MPV_FORMAT_NONE {
                currentTime = 0
            }
        case .duration:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                duration = ptr.pointee
                syncSystemIntegrations()
            } else if property.format == MPV_FORMAT_NONE {
                duration = 0
                syncSystemIntegrations()
            }
        case .pause:
            if property.format == MPV_FORMAT_FLAG, let ptr = property.data?.assumingMemoryBound(to: Int32.self) {
                isPaused = ptr.pointee != 0
                syncSystemIntegrations()
            } else if property.format == MPV_FORMAT_NONE {
                isPaused = false
                syncSystemIntegrations()
            }
        case .volume:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                volume = ptr.pointee
            }
        case .mute:
            if property.format == MPV_FORMAT_FLAG, let ptr = property.data?.assumingMemoryBound(to: Int32.self) {
                isMuted = ptr.pointee != 0
            }
        case .speed:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                playbackSpeed = ptr.pointee
                syncSystemIntegrations()
            }
        case .trackList:
            if property.format == MPV_FORMAT_STRING,
               let cStrPtr = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                parseTrackListJSON(String(cString: cStrPtr))
            } else if property.format == MPV_FORMAT_NONE {
                audioTracks = []
                subtitleTracks = []
            }
        case .chapterList:
            if property.format == MPV_FORMAT_STRING,
               let cStrPtr = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                parseChapterListJSON(String(cString: cStrPtr))
            } else if property.format == MPV_FORMAT_NONE {
                chapters = []
            }
        case .chapter:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                currentChapterIndex = Int(ptr.pointee)
                syncSystemIntegrations()
            } else if property.format == MPV_FORMAT_NONE {
                currentChapterIndex = -1
            }
        case .aid:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                selectedAudioTrackID = Int(ptr.pointee)
            } else if property.format == MPV_FORMAT_NONE {
                selectedAudioTrackID = 0
            }
        case .sid:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                selectedSubtitleTrackID = Int(ptr.pointee)
            } else if property.format == MPV_FORMAT_NONE {
                selectedSubtitleTrackID = 0
            }
        case .subDelay:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                subtitleDelaySeconds = ptr.pointee
            } else if property.format == MPV_FORMAT_NONE {
                subtitleDelaySeconds = 0
            }
        case .interlaced:
            if property.format == MPV_FORMAT_FLAG, let ptr = property.data?.assumingMemoryBound(to: Int32.self) {
                let newInterlaced = ptr.pointee != 0
                if newInterlaced != isVideoInterlaced {
                    isVideoInterlaced = newInterlaced
                    applyDeinterlaceAndHardwareDecoder()
                    updateResolutionLabel()
                }
            } else if property.format == MPV_FORMAT_NONE {
                if isVideoInterlaced {
                    isVideoInterlaced = false
                    applyDeinterlaceAndHardwareDecoder()
                    updateResolutionLabel()
                }
            }
        case .hwdecCurrent:
            if property.format == MPV_FORMAT_STRING,
               let cStrPtr = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                activeHardwareDecoder = String(cString: cStrPtr)
            } else {
                activeHardwareDecoder = "sw"
            }
        case .videoWidth:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                cachedVideoWidth = ptr.pointee
                updateResolutionLabel()
            } else if property.format == MPV_FORMAT_NONE {
                cachedVideoWidth = 0
                updateResolutionLabel()
            }
        case .videoHeight:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                cachedVideoHeight = ptr.pointee
                updateResolutionLabel()
            } else if property.format == MPV_FORMAT_NONE {
                cachedVideoHeight = 0
                updateResolutionLabel()
            }
        case .mediaTitle:
            if property.format == MPV_FORMAT_STRING,
               let cStrPtr = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                mediaTitle = String(cString: cStrPtr)
                syncSystemIntegrations()
            } else if property.format == MPV_FORMAT_NONE {
                mediaTitle = ""
                syncSystemIntegrations()
            }
        case .videoGamma:
            if property.format == MPV_FORMAT_STRING,
               let cStrPtr = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                let newTransfer = HDRTransferMode.fromMPVGamma(String(cString: cStrPtr))
                if newTransfer != hdrTransferMode {
                    hdrTransferMode = newTransfer
                    applyHDRColorspaceHint()
                }
            } else if property.format == MPV_FORMAT_NONE {
                if hdrTransferMode != .sdr {
                    hdrTransferMode = .sdr
                    applyHDRColorspaceHint()
                }
            }
        case .estimatedFPS:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                estimatedFPS = ptr.pointee
            } else if property.format == MPV_FORMAT_NONE {
                estimatedFPS = 0
            }
        case .videoBitrate:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                videoBitrateKbps = ptr.pointee / 1000.0
            } else if property.format == MPV_FORMAT_NONE {
                videoBitrateKbps = 0
            }
        case .discMenuActive:
            if property.format == MPV_FORMAT_FLAG, let ptr = property.data?.assumingMemoryBound(to: Int32.self) {
                isDiscMenuActive = ptr.pointee != 0
            } else if property.format == MPV_FORMAT_NONE {
                isDiscMenuActive = false
            }
        }
    }

    private func updateResolutionLabel() {
        guard cachedVideoWidth > 0, cachedVideoHeight > 0 else {
            videoResolution = ""
            return
        }
        let suffix = isVideoInterlaced ? "i" : "p"
        videoResolution = "\(cachedVideoWidth)×\(cachedVideoHeight)\(suffix)"
    }

    private func parseTrackListJSON(_ jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              let rawTracks = try? JSONDecoder().decode([MPVRawTrack].self, from: data) else {
            return
        }

        audioTracks = rawTracks.filter { $0.type == "audio" }.map {
            MediaTrack(
                id: $0.id,
                kind: .audio,
                codec: $0.codec ?? "",
                language: $0.lang ?? "",
                title: $0.title ?? "",
                isExternal: $0.external ?? false,
                isSelected: $0.selected ?? false
            )
        }
        subtitleTracks = rawTracks.filter { $0.type == "sub" }.map {
            MediaTrack(
                id: $0.id,
                kind: .subtitle,
                codec: $0.codec ?? "",
                language: $0.lang ?? "",
                title: $0.title ?? "",
                isExternal: $0.external ?? false,
                isSelected: $0.selected ?? false
            )
        }
    }

    private func parseChapterListJSON(_ jsonString: String) {
        guard let data = jsonString.data(using: .utf8),
              let rawChapters = try? JSONDecoder().decode([MPVRawChapter].self, from: data) else {
            return
        }

        chapters = rawChapters.enumerated().map { idx, ch in
            ChapterMarker(
                id: idx,
                title: (ch.title?.isEmpty == false ? ch.title! : "Chapter \(idx + 1)"),
                startSeconds: ch.time ?? 0
            )
        }
    }

    // MARK: - C Helper Wrappers

    private func setOption(_ handle: OpaquePointer, _ name: String, _ value: String) {
        _ = mpv_set_option_string(handle, name, value)
    }

    private func setPropertyStringAsync(_ handle: OpaquePointer, _ name: String, _ value: String) {
        value.withCString { cStr in
            var ptr: UnsafePointer<CChar>? = cStr
            _ = mpv_set_property_async(handle, 0, name, MPV_FORMAT_STRING, &ptr)
        }
    }

    private func setPropertyFlagAsync(_ handle: OpaquePointer, _ name: String, _ value: Bool) {
        var flag: Int32 = value ? 1 : 0
        _ = mpv_set_property_async(handle, 0, name, MPV_FORMAT_FLAG, &flag)
    }

    private func setPropertyInt64Async(_ handle: OpaquePointer, _ name: String, _ value: Int64) {
        var val = value
        _ = mpv_set_property_async(handle, 0, name, MPV_FORMAT_INT64, &val)
    }

    private func setPropertyDoubleAsync(_ handle: OpaquePointer, _ name: String, _ value: Double) {
        var val = value
        _ = mpv_set_property_async(handle, 0, name, MPV_FORMAT_DOUBLE, &val)
    }

    @discardableResult
    private func sendCommandAsync(
        _ handle: OpaquePointer,
        _ args: [String],
        replyUserData: UInt64 = 0
    ) -> Int32 {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil {
                free(ptr)
            }
        }
        return cStrings.withUnsafeMutableBufferPointer { buffer in
            var constPtrs: [UnsafePointer<CChar>?] = buffer.map { UnsafePointer($0) }
            return constPtrs.withUnsafeMutableBufferPointer { constBuf in
                mpv_command_async(handle, replyUserData, constBuf.baseAddress)
            }
        }
    }
}

/// Weak-referencing, coalescing wakeup bridge so `libmpv`'s wakeup callback never creates
/// a retain cycle on `MPVEngine` and collapses bursty 60fps events into a single MainActor drain.
private final class EngineWakeupBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var engine: MPVEngine?
    private var isDrainScheduled = false

    init(engine: MPVEngine) {
        self.engine = engine
    }

    func invalidate() {
        lock.lock()
        engine = nil
        isDrainScheduled = false
        lock.unlock()
    }

    func signalWakeup() {
        lock.lock()
        guard engine != nil, !isDrainScheduled else {
            lock.unlock()
            return
        }
        isDrainScheduled = true
        lock.unlock()

        Task { @MainActor [self] in
            self.runDrain()
        }
    }

    @MainActor
    private func runDrain() {
        lock.lock()
        isDrainScheduled = false
        let target = engine
        lock.unlock()
        target?.drainEventsOnMainActor()
    }
}

private func mpvEngineWakeupCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<EngineWakeupBox>.fromOpaque(context).takeUnretainedValue()
    box.signalWakeup()
}

private struct MPVRawTrack: Decodable {
    let id: Int
    let type: String
    let title: String?
    let lang: String?
    let codec: String?
    let selected: Bool?
    let external: Bool?
}

private struct MPVRawChapter: Decodable {
    let title: String?
    let time: Double?
}
