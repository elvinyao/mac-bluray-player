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
/// Supports Blu-ray `bd://mpls/<id>`, `bd://menu`, DVD `dvd://`, ISO images, and local files,
/// with automatic `videotoolbox-copy` switching for interlaced Japanese discs and full subtitle/audio control.
@MainActor
public final class MPVEngine: ObservableObject, PlaybackEngine {
    @Published public private(set) var mode: PlaybackMode = .title
    @Published public private(set) var isReady: Bool = false
    @Published public private(set) var isActive: Bool = false
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var isPaused: Bool = false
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
    @Published public private(set) var lastError: String?

    @Published public var deinterlaceMode: DeinterlaceMode = .auto {
        didSet {
            applyDeinterlaceAndHardwareDecoder()
        }
    }

    public var decryptionBridge: DecryptionBridge = DecryptionBridge()
    public var onBeforeShutdown: (() -> Void)?

    /// Exposes the raw `mpv_handle` for `MPVOpenGLLayer` render context attachment.
    public private(set) var rawHandle: OpaquePointer?

    private nonisolated let eventQueue = DispatchQueue(label: "com.elvinyao.mac-bluray-player.mpv-events")
    private var wakeupContext: UnsafeMutableRawPointer?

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
    }

    public init() {}

    deinit {
        if let ctx = wakeupContext {
            Unmanaged<MPVEngine>.fromOpaque(ctx).release()
        }
    }

    /// Initializes the underlying `mpv_handle` once before playback begins.
    public func initializeIfNeeded() throws {
        guard rawHandle == nil else { return }

        #if canImport(Darwin)
        // libmpv strictly requires C numeric locale before mpv_initialize().
        setlocale(LC_NUMERIC, "C")
        // Prevent libmpv from hijacking the macOS Dock icon.
        setenv("MPVBUNDLE", "true", 1)
        #endif

        decryptionBridge.applyToProcess()

        guard let handle = mpv_create() else {
            throw MPVEngineError.handleCreationFailed
        }

        // Core macOS embedded playback defaults.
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

        let initStatus = mpv_initialize(handle)
        guard initStatus >= 0 else {
            mpv_terminate_destroy(handle)
            throw MPVEngineError.initializationFailed(code: initStatus)
        }

        self.rawHandle = handle
        self.isReady = true
        registerPropertyObservers(handle)

        let ctx = Unmanaged.passRetained(self).toOpaque()
        self.wakeupContext = ctx
        mpv_set_wakeup_callback(handle, mpvEngineWakeupCallback, ctx)
        applyDeinterlaceAndHardwareDecoder()
    }

    /// Cleanly detaches render context and terminates `libmpv`.
    public func shutdown() {
        guard let handle = rawHandle else { return }
        mpv_set_wakeup_callback(handle, nil, nil)
        onBeforeShutdown?()
        onBeforeShutdown = nil

        rawHandle = nil
        isReady = false
        isActive = false
        mpv_terminate_destroy(handle)

        if let ctx = wakeupContext {
            Unmanaged<MPVEngine>.fromOpaque(ctx).release()
            wakeupContext = nil
        }
    }

    // MARK: - Media Loading

    public func loadBluRayPlaylist(playlistID: Int, discPath: String) throws {
        decryptionBridge.applyToProcess()
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .title
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyString(handle, "disc-menu", "no")
        setPropertyString(handle, "bluray-device", discPath)
        try sendCommand(handle, ["loadfile", MPVPlaybackConfigBuilder.bluRayPlaylistTarget(playlistID: playlistID), "replace"])
    }

    public func loadBluRayMenu(discPath: String) throws {
        decryptionBridge.applyToProcess()
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .menu
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyString(handle, "disc-menu", "yes")
        setPropertyString(handle, "bluray-device", discPath)
        try sendCommand(handle, ["loadfile", MPVPlaybackConfigBuilder.bluRayMenuTarget(), "replace"])
    }

    public func loadDVD(discPath: String) throws {
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .title
        lastError = nil
        isLoading = true
        isActive = true

        setPropertyString(handle, "dvd-device", discPath)
        try sendCommand(handle, ["loadfile", MPVPlaybackConfigBuilder.dvdTarget(), "replace"])
    }

    public func loadFile(url: URL) throws {
        decryptionBridge.applyToProcess()
        try initializeIfNeeded()
        guard let handle = rawHandle else { return }

        mode = .title
        lastError = nil
        isLoading = true
        isActive = true

        try sendCommand(handle, ["loadfile", url.path, "replace"])
    }

    // MARK: - Transport Controls

    public func pause() {
        guard let handle = rawHandle else { return }
        var flag: Int32 = 1
        mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
    }

    public func resume() {
        guard let handle = rawHandle else { return }
        var flag: Int32 = 0
        mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &flag)
    }

    public func togglePause() {
        if isPaused { resume() } else { pause() }
    }

    public func stop() {
        guard let handle = rawHandle else { return }
        _ = try? sendCommand(handle, ["stop"])
        isActive = false
        isLoading = false
        currentTime = 0
        duration = 0
        chapters = []
        audioTracks = []
        subtitleTracks = []
    }

    public func seek(to seconds: Double) {
        guard let handle = rawHandle else { return }
        let clamped = max(0, seconds)
        _ = try? sendCommand(handle, ["seek", String(format: "%.3f", clamped), "absolute"])
    }

    public func seekRelative(_ deltaSeconds: Double) {
        guard let handle = rawHandle else { return }
        _ = try? sendCommand(handle, ["seek", String(format: "%.3f", deltaSeconds), "relative"])
    }

    public func selectChapter(_ index: Int) {
        guard let handle = rawHandle, index >= 0 else { return }
        var value = Int64(index)
        mpv_set_property(handle, "chapter", MPV_FORMAT_INT64, &value)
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
        var clamped = min(max(newVolume, 0), 130)
        mpv_set_property(handle, "volume", MPV_FORMAT_DOUBLE, &clamped)
    }

    public func toggleMute() {
        guard let handle = rawHandle else { return }
        var flag: Int32 = isMuted ? 0 : 1
        mpv_set_property(handle, "mute", MPV_FORMAT_FLAG, &flag)
    }

    public func setSpeed(_ speed: Double) {
        guard let handle = rawHandle else { return }
        var clamped = min(max(speed, 0.25), 4.0)
        mpv_set_property(handle, "speed", MPV_FORMAT_DOUBLE, &clamped)
    }

    // MARK: - Tracks, External Subtitles & Deinterlace

    public func selectAudioTrack(_ trackID: Int) {
        guard let handle = rawHandle else { return }
        if trackID <= 0 {
            setPropertyString(handle, "aid", "no")
        } else {
            setPropertyString(handle, "aid", "\(trackID)")
        }
    }

    public func selectSubtitleTrack(_ trackID: Int) {
        guard let handle = rawHandle else { return }
        if trackID <= 0 {
            setPropertyString(handle, "sid", "no")
        } else {
            setPropertyString(handle, "sid", "\(trackID)")
        }
    }

    public func addExternalSubtitle(url: URL) {
        guard let handle = rawHandle else { return }
        _ = try? sendCommand(handle, ["sub-add", url.path, "select"])
    }

    public func adjustSubtitleDelay(by deltaSeconds: Double) {
        setSubtitleDelay(subtitleDelaySeconds + deltaSeconds)
    }

    public func setSubtitleDelay(_ seconds: Double) {
        guard let handle = rawHandle else { return }
        var value = seconds
        mpv_set_property(handle, "sub-delay", MPV_FORMAT_DOUBLE, &value)
    }

    public func cycleDeinterlaceMode() {
        let all = DeinterlaceMode.allCases
        if let idx = all.firstIndex(of: deinterlaceMode) {
            deinterlaceMode = all[(idx + 1) % all.count]
        }
    }

    private func applyDeinterlaceAndHardwareDecoder() {
        guard let handle = rawHandle else { return }
        let hwdec = MPVPlaybackConfigBuilder.resolvedHardwareDecoder(
            isInterlaced: isVideoInterlaced,
            deinterlaceMode: deinterlaceMode
        )
        let options = MPVPlaybackConfigBuilder.deinterlaceOptions(for: deinterlaceMode)
        setPropertyString(handle, "hwdec", hwdec)
        setPropertyString(handle, "deinterlace", options.deinterlace)
        setPropertyString(handle, "vf", options.vf)
    }

    // MARK: - Event Pumping & Property Observers

    private func registerPropertyObservers(_ handle: OpaquePointer) {
        mpv_observe_property(handle, ObservedProperty.timePos.rawValue, "time-pos", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.duration.rawValue, "duration", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.pause.rawValue, "pause", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, ObservedProperty.volume.rawValue, "volume", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.mute.rawValue, "mute", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, ObservedProperty.speed.rawValue, "speed", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.trackList.rawValue, "track-list", MPV_FORMAT_NONE)
        mpv_observe_property(handle, ObservedProperty.chapterList.rawValue, "chapter-list", MPV_FORMAT_NONE)
        mpv_observe_property(handle, ObservedProperty.chapter.rawValue, "chapter", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.aid.rawValue, "aid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.sid.rawValue, "sid", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.subDelay.rawValue, "sub-delay", MPV_FORMAT_DOUBLE)
        mpv_observe_property(handle, ObservedProperty.interlaced.rawValue, "video-params/interlaced", MPV_FORMAT_FLAG)
        mpv_observe_property(handle, ObservedProperty.hwdecCurrent.rawValue, "hwdec-current", MPV_FORMAT_STRING)
        mpv_observe_property(handle, ObservedProperty.videoWidth.rawValue, "video-params/w", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.videoHeight.rawValue, "video-params/h", MPV_FORMAT_INT64)
        mpv_observe_property(handle, ObservedProperty.mediaTitle.rawValue, "media-title", MPV_FORMAT_STRING)
    }

    nonisolated fileprivate func scheduleEventDrain() {
        eventQueue.async { [weak self] in
            Task { @MainActor [weak self] in
                self?.drainEventsOnMainActor()
            }
        }
    }

    private var cachedVideoWidth: Int64 = 0
    private var cachedVideoHeight: Int64 = 0

    private func drainEventsOnMainActor() {
        guard let handle = rawHandle else { return }
        while true {
            guard let eventPtr = mpv_wait_event(handle, 0) else { break }
            let event = eventPtr.pointee
            if event.event_id == MPV_EVENT_NONE {
                break
            }

            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                isLoading = false
                refreshTrackList(handle)
                refreshChapterList(handle)
            case MPV_EVENT_END_FILE:
                isLoading = false
                if let endPtr = event.data?.assumingMemoryBound(to: mpv_event_end_file.self) {
                    if endPtr.pointee.reason == MPV_END_FILE_REASON_ERROR {
                        let errCode = endPtr.pointee.error
                        let errCStr = mpv_error_string(errCode)
                        lastError = errCStr.map { String(cString: $0) } ?? "Playback error (\(errCode))"
                    }
                }
            case MPV_EVENT_PROPERTY_CHANGE:
                guard let propPtr = event.data?.assumingMemoryBound(to: mpv_event_property.self) else { continue }
                handlePropertyChange(
                    handle: handle,
                    replyUserData: event.reply_userdata,
                    property: propPtr.pointee
                )
            default:
                break
            }
        }
    }

    private func handlePropertyChange(
        handle: OpaquePointer,
        replyUserData: UInt64,
        property: mpv_event_property
    ) {
        guard let observed = ObservedProperty(rawValue: replyUserData) else { return }

        switch observed {
        case .timePos:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                currentTime = ptr.pointee
            }
        case .duration:
            if property.format == MPV_FORMAT_DOUBLE, let ptr = property.data?.assumingMemoryBound(to: Double.self) {
                duration = ptr.pointee
            }
        case .pause:
            if property.format == MPV_FORMAT_FLAG, let ptr = property.data?.assumingMemoryBound(to: Int32.self) {
                isPaused = ptr.pointee != 0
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
            }
        case .trackList:
            refreshTrackList(handle)
        case .chapterList:
            refreshChapterList(handle)
        case .chapter:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                currentChapterIndex = Int(ptr.pointee)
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
            }
        case .interlaced:
            if property.format == MPV_FORMAT_FLAG, let ptr = property.data?.assumingMemoryBound(to: Int32.self) {
                let newInterlaced = ptr.pointee != 0
                if newInterlaced != isVideoInterlaced {
                    isVideoInterlaced = newInterlaced
                    applyDeinterlaceAndHardwareDecoder()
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
            }
        case .videoHeight:
            if property.format == MPV_FORMAT_INT64, let ptr = property.data?.assumingMemoryBound(to: Int64.self) {
                cachedVideoHeight = ptr.pointee
                updateResolutionLabel()
            }
        case .mediaTitle:
            if property.format == MPV_FORMAT_STRING,
               let cStrPtr = property.data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee {
                mediaTitle = String(cString: cStrPtr)
            }
        }
    }

    private func updateResolutionLabel() {
        guard cachedVideoWidth > 0, cachedVideoHeight > 0 else { return }
        let suffix = isVideoInterlaced ? "i" : "p"
        videoResolution = "\(cachedVideoWidth)×\(cachedVideoHeight)\(suffix)"
    }

    private func refreshTrackList(_ handle: OpaquePointer) {
        guard let jsonCStr = mpv_get_property_string(handle, "track-list") else { return }
        defer { mpv_free(jsonCStr) }
        let jsonString = String(cString: jsonCStr)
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

    private func refreshChapterList(_ handle: OpaquePointer) {
        guard let jsonCStr = mpv_get_property_string(handle, "chapter-list") else { return }
        defer { mpv_free(jsonCStr) }
        let jsonString = String(cString: jsonCStr)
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
        mpv_set_option_string(handle, name, value)
    }

    private func setPropertyString(_ handle: OpaquePointer, _ name: String, _ value: String) {
        mpv_set_property_string(handle, name, value)
    }

    private func sendCommand(_ handle: OpaquePointer, _ args: [String]) throws {
        var cStrings: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cStrings.append(nil)
        defer {
            for ptr in cStrings where ptr != nil {
                free(ptr)
            }
        }
        let status: Int32 = cStrings.withUnsafeMutableBufferPointer { buffer in
            var constPtrs: [UnsafePointer<CChar>?] = buffer.map { UnsafePointer($0) }
            return constPtrs.withUnsafeMutableBufferPointer { constBuf in
                mpv_command(handle, constBuf.baseAddress)
            }
        }
        if status < 0 {
            throw MPVEngineError.commandFailed(command: args.first ?? "", code: status)
        }
    }
}

private func mpvEngineWakeupCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let engine = Unmanaged<MPVEngine>.fromOpaque(context).takeUnretainedValue()
    engine.scheduleEventDrain()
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
