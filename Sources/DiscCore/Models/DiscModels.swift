import Foundation

/// Optical disc format detected on a mounted volume or image.
public enum MediaType: String, Sendable, Codable, Equatable {
    case uhdBluRay = "4K UHD Blu-ray"
    case bluRay = "Blu-ray"
    case dvdVideo = "DVD-Video"
    case dataDisc = "Data Disc"
    case blankDisc = "Blank Disc"
    case unknown = "Unknown"
}

/// Software Blu-ray region code passed to `libbluray` (`BLURAY_PLAYER_SETTING_REGION_CODE`).
public enum BluRayRegion: String, Sendable, Codable, Equatable, CaseIterable {
    /// Japan, North America, Taiwan, Hong Kong, Korea.
    case regionA = "A"
    /// Europe, Africa, Oceania.
    case regionB = "B"
    /// China, Russia, Central/South Asia.
    case regionC = "C"

    public var libblurayMask: UInt32 {
        switch self {
        case .regionA: return 1
        case .regionB: return 2
        case .regionC: return 4
        }
    }

    public var displayName: String {
        switch self {
        case .regionA: return "Region A (日本 / 北美 / 港台韩)"
        case .regionB: return "Region B (欧洲 / 澳新)"
        case .regionC: return "Region C (中国大陆)"
        }
    }
}

/// Logical classification of a Blu-ray/DVD playlist title.
public enum TitleCategory: String, Sendable, Codable, Equatable {
    case mainFeature = "Main Feature"
    case playAll = "Play All"
    case episode = "Episode"
    case extra = "Extra / Bonus"
    case obfuscated = "Suspected ScreenPass"
}

/// Playback mode supported by the unified libmpv 0.42+ engine.
public enum PlaybackMode: String, Sendable, Codable, Equatable {
    /// Default mode opening `bd://mpls/<playlist_id>` directly.
    case title
    /// Interactive HDMV / BD-J / DVD menu mode (`bd://menu`, `--disc-menu=yes`).
    case menu
}

/// Deinterlacing & IVTC presets tailored for Japanese 1080i concerts and 480i/1080i anime.
public enum DeinterlaceMode: String, Sendable, Codable, Equatable, CaseIterable {
    case off = "Off"
    case auto = "Auto (BWDIF)"
    case bob60p = "Concert 60p (BWDIF Bob)"
    case ivtc24p = "Anime 24p (IVTC)"
}

/// Decryption backend selection passed to libbluray via `LIBAACS_PATH` / `LIBBDPLUS_PATH`.
public enum DecryptionBackend: String, Sendable, Codable, Equatable, CaseIterable {
    /// MakeMKV `libmmbd_new.dylib` (recommended for latest JP BDs and mandatory for 4K UHD).
    case makeMKV = "MakeMKV (libmmbd_new)"
    /// Open-source `libaacs >= 0.12.0` + `KEYDB.cfg` (AACS 1.x only).
    case libaacs = "Open-source (libaacs + KEYDB.cfg)"
    /// No explicit decryption library override (unencrypted discs / BDMV / ISO).
    case none = "None (Unencrypted only)"
}

/// Hardware optical drive summary discovered via IOKit / DiskArbitration.
public struct OpticalDrive: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let bsdName: String
    public let vendor: String
    public let model: String
    public let firmwareRevision: String?
    public let mountPath: String?
    public let volumeName: String?
    public let mediaType: MediaType
    public let isEjectable: Bool
    /// Normalized BSD node that owns the active `mountPath` (e.g., `"disk4"` for whole-disk UDF or `"disk4s1"` for a slice).
    public let mountedBSDName: String?

    public init(
        id: String,
        bsdName: String,
        vendor: String,
        model: String,
        firmwareRevision: String? = nil,
        mountPath: String? = nil,
        volumeName: String? = nil,
        mediaType: MediaType = .unknown,
        isEjectable: Bool = true,
        mountedBSDName: String? = nil
    ) {
        self.id = id
        self.bsdName = bsdName
        self.vendor = vendor
        self.model = model
        self.firmwareRevision = firmwareRevision
        self.mountPath = mountPath
        self.volumeName = volumeName
        self.mediaType = mediaType
        self.isEjectable = isEjectable
        self.mountedBSDName = mountedBSDName
    }

    public var displayTitle: String {
        if let volumeName, !volumeName.isEmpty {
            return volumeName
        }
        let hw = [vendor, model].filter { !$0.isEmpty }.joined(separator: " ")
        return hw.isEmpty ? bsdName : hw
    }
}

/// Thumbnail entry parsed from `BDMV/META/DL/bdmt_*.xml` or `libbluray`'s `bd_get_meta`.
public struct DiscThumbnail: Sendable, Codable, Equatable {
    public let filename: String
    public let size: String?
    public let resolvedURL: URL?

    public init(filename: String, size: String? = nil, resolvedURL: URL? = nil) {
        self.filename = filename
        self.size = size
        self.resolvedURL = resolvedURL
    }
}

/// Disc metadata extracted from BDMT XML or fallback sources.
public struct DiscMetadata: Sendable, Codable, Equatable {
    public let title: String
    public let languageCode: String?
    public let setNumber: Int?
    public let totalSets: Int?
    public let thumbnails: [DiscThumbnail]

    public init(
        title: String,
        languageCode: String? = nil,
        setNumber: Int? = nil,
        totalSets: Int? = nil,
        thumbnails: [DiscThumbnail] = []
    ) {
        self.title = title
        self.languageCode = languageCode
        self.setNumber = setNumber
        self.totalSets = totalSets
        self.thumbnails = thumbnails
    }
}

/// Single M2TS clip segment referenced by a Blu-ray MPLS playlist.
public struct PlaylistClip: Sendable, Codable, Equatable {
    public let clipID: String
    public let durationSeconds: Double
    public let inTimeSeconds: Double
    public let outTimeSeconds: Double

    public init(
        clipID: String,
        durationSeconds: Double,
        inTimeSeconds: Double = 0,
        outTimeSeconds: Double = 0
    ) {
        self.clipID = clipID
        self.durationSeconds = durationSeconds
        self.inTimeSeconds = inTimeSeconds
        self.outTimeSeconds = outTimeSeconds
    }
}

/// Chapter marker inside a Blu-ray/DVD playlist or active playback stream.
public struct ChapterMarker: Sendable, Codable, Equatable, Identifiable {
    public let id: Int
    public let title: String
    public let startSeconds: Double
    public let durationSeconds: Double

    public init(id: Int, title: String, startSeconds: Double, durationSeconds: Double = 0) {
        self.id = id
        self.title = title
        self.startSeconds = startSeconds
        self.durationSeconds = durationSeconds
    }
}

/// Audio or subtitle track metadata discovered from `libbluray` or live `libmpv`.
public struct MediaTrack: Sendable, Codable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Codable, Equatable {
        case video
        case audio
        case subtitle
    }

    public let id: Int
    public let kind: Kind
    public let codec: String
    public let language: String
    public let title: String
    public let isExternal: Bool
    public let isSelected: Bool

    public init(
        id: Int,
        kind: Kind,
        codec: String = "",
        language: String = "",
        title: String = "",
        isExternal: Bool = false,
        isSelected: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.codec = codec
        self.language = language
        self.title = title
        self.isExternal = isExternal
        self.isSelected = isSelected
    }

    public var displayLabel: String {
        var parts: [String] = []
        if !title.isEmpty {
            parts.append(title)
        }
        if !language.isEmpty && !title.localizedCaseInsensitiveContains(language) {
            parts.append(language.uppercased())
        }
        if !codec.isEmpty {
            parts.append(codec)
        }
        if isExternal {
            parts.append("External")
        }
        return parts.isEmpty ? "Track #\(id)" : parts.joined(separator: " · ")
    }
}

/// Inspected Blu-ray MPLS playlist or DVD title ready for selection in the Disc Browser.
public struct PlaylistTitle: Sendable, Codable, Equatable, Identifiable {
    public let id: Int
    /// Actual MPLS playlist number (e.g., 1 for `00001.mpls`), used in `bd://mpls/<playlistID>`.
    public let playlistID: Int
    public let durationSeconds: Double
    public let category: TitleCategory
    public let videoSummary: String
    public let isInterlaced: Bool
    public let isUHD: Bool
    public let clips: [PlaylistClip]
    public let chapters: [ChapterMarker]
    public let audioTracks: [MediaTrack]
    public let subtitleTracks: [MediaTrack]
    public let duplicatePlaylistIDs: [Int]

    public init(
        id: Int? = nil,
        playlistID: Int,
        durationSeconds: Double,
        category: TitleCategory = .extra,
        videoSummary: String = "",
        isInterlaced: Bool = false,
        isUHD: Bool = false,
        clips: [PlaylistClip] = [],
        chapters: [ChapterMarker] = [],
        audioTracks: [MediaTrack] = [],
        subtitleTracks: [MediaTrack] = [],
        duplicatePlaylistIDs: [Int] = []
    ) {
        self.id = id ?? playlistID
        self.playlistID = playlistID
        self.durationSeconds = durationSeconds
        self.category = category
        self.videoSummary = videoSummary
        self.isInterlaced = isInterlaced
        self.isUHD = isUHD
        self.clips = clips
        self.chapters = chapters
        self.audioTracks = audioTracks
        self.subtitleTracks = subtitleTracks
        self.duplicatePlaylistIDs = duplicatePlaylistIDs
    }

    public var formattedDuration: String {
        let total = max(0, Int(durationSeconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public var mplsFileName: String {
        String(format: "%05d.mpls", playlistID)
    }
}

/// Complete inspection result for a mounted disc, local BDMV/VIDEO_TS folder, or ISO image.
public struct DiscInspectionResult: Sendable, Codable, Equatable {
    public let sourceURL: URL
    public let mediaType: MediaType
    public let metadata: DiscMetadata
    public let discID: String?
    public let titles: [PlaylistTitle]
    public let aacsDetected: Bool
    public let aacsHandled: Bool
    public let aacsErrorCode: Int32?
    public let bdplusDetected: Bool
    public let bdplusHandled: Bool
    public let bdjDetected: Bool
    public let screenPassSuspected: Bool
    public let warningMessage: String?

    public init(
        sourceURL: URL,
        mediaType: MediaType,
        metadata: DiscMetadata,
        discID: String? = nil,
        titles: [PlaylistTitle] = [],
        aacsDetected: Bool = false,
        aacsHandled: Bool = true,
        aacsErrorCode: Int32? = nil,
        bdplusDetected: Bool = false,
        bdplusHandled: Bool = true,
        bdjDetected: Bool = false,
        screenPassSuspected: Bool = false,
        warningMessage: String? = nil
    ) {
        self.sourceURL = sourceURL
        self.mediaType = mediaType
        self.metadata = metadata
        self.discID = discID
        self.titles = titles
        self.aacsDetected = aacsDetected
        self.aacsHandled = aacsHandled
        self.aacsErrorCode = aacsErrorCode
        self.bdplusDetected = bdplusDetected
        self.bdplusHandled = bdplusHandled
        self.bdjDetected = bdjDetected
        self.screenPassSuspected = screenPassSuspected
        self.warningMessage = warningMessage
    }
}

/// Diagnostic check severity in Environment Doctor.
public enum DiagnosticSeverity: String, Sendable, Codable, Equatable {
    case ok
    case warning
    case error
    case info
}

/// Single check result reported by `EnvironmentDoctor`.
public struct DiagnosticItem: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let severity: DiagnosticSeverity
    public let summary: String
    public let detail: String?

    public init(
        id: String,
        title: String,
        severity: DiagnosticSeverity,
        summary: String,
        detail: String? = nil
    ) {
        self.id = id
        self.title = title
        self.severity = severity
        self.summary = summary
        self.detail = detail
    }
}
