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

    public init(
        id: String,
        bsdName: String,
        vendor: String,
        model: String,
        firmwareRevision: String? = nil,
        mountPath: String? = nil,
        volumeName: String? = nil,
        mediaType: MediaType = .unknown
    ) {
        self.id = id
        self.bsdName = bsdName
        self.vendor = vendor
        self.model = model
        self.firmwareRevision = firmwareRevision
        self.mountPath = mountPath
        self.volumeName = volumeName
        self.mediaType = mediaType
    }
}

/// Thumbnail entry parsed from `BDMV/META/DL/bdmt_*.xml`.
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
