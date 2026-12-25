import CryptoKit
import Foundation

/// Per-disc playback resume state keyed by deterministic disc fingerprint (never macOS Volume UUID).
public struct DiscBookmark: Sendable, Codable, Equatable {
    public let discID: String
    public let playlistID: Int
    public let positionSeconds: Double
    public let audioTrackID: Int?
    public let subtitleTrackID: Int?
    public let subtitleDelaySeconds: Double
    public let updatedAt: Date

    public init(
        discID: String,
        playlistID: Int,
        positionSeconds: Double,
        audioTrackID: Int? = nil,
        subtitleTrackID: Int? = nil,
        subtitleDelaySeconds: Double = 0,
        updatedAt: Date = Date()
    ) {
        self.discID = discID
        self.playlistID = playlistID
        self.positionSeconds = positionSeconds
        self.audioTrackID = audioTrackID
        self.subtitleTrackID = subtitleTrackID
        self.subtitleDelaySeconds = subtitleDelaySeconds
        self.updatedAt = updatedAt
    }
}

/// Persists and computes deterministic optical disc identifiers (AACS disc ID or BDMV/VIDEO_TS structural SHA-256).
public final class DiscBookmarkStore: @unchecked Sendable {
    private let storageURL: URL
    private let lock = NSLock()

    public init(storageURL: URL) {
        self.storageURL = storageURL
    }

    /// Computes a deterministic SHA-256 fingerprint for a Blu-ray (`BDMV`) or DVD (`VIDEO_TS`) root directory.
    public static func computeFingerprint(for discRoot: URL) -> String? {
        let fm = FileManager.default
        let bdmvDir = discRoot.appendingPathComponent("BDMV", isDirectory: true)
        let videoTSDir = discRoot.appendingPathComponent("VIDEO_TS", isDirectory: true)

        var hasher = SHA256()
        var hashedAnything = false

        if fm.fileExists(atPath: bdmvDir.path) {
            hasher.update(data: Data("BDMV:".utf8))
            for relative in ["index.bdmv", "MovieObject.bdmv"] {
                let fileURL = bdmvDir.appendingPathComponent(relative)
                if let data = try? Data(contentsOf: fileURL) {
                    hasher.update(data: data)
                    hashedAnything = true
                }
            }
            let playlistDir = bdmvDir.appendingPathComponent("PLAYLIST", isDirectory: true)
            if let items = try? fm.contentsOfDirectory(
                at: playlistDir,
                includingPropertiesForKeys: [.fileSizeKey]
            ) {
                for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let size = (try? item.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    hasher.update(data: Data("\(item.lastPathComponent):\(size);".utf8))
                    hashedAnything = true
                }
            }
        } else if fm.fileExists(atPath: videoTSDir.path) {
            hasher.update(data: Data("DVD:".utf8))
            for relative in ["VIDEO_TS.IFO", "VTS_01_0.IFO"] {
                let fileURL = videoTSDir.appendingPathComponent(relative)
                if let data = try? Data(contentsOf: fileURL) {
                    hasher.update(data: data)
                    hashedAnything = true
                }
            }
        }

        guard hashedAnything else { return nil }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func save(_ bookmark: DiscBookmark) throws {
        lock.lock()
        defer { lock.unlock() }

        var all = loadAllUnlocked()
        all[bookmark.discID] = bookmark

        let parent = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(all)
        try data.write(to: storageURL, options: .atomic)
    }

    public func load(discID: String) -> DiscBookmark? {
        lock.lock()
        defer { lock.unlock() }
        return loadAllUnlocked()[discID]
    }

    private func loadAllUnlocked() -> [String: DiscBookmark] {
        guard let data = try? Data(contentsOf: storageURL) else {
            return [:]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: DiscBookmark].self, from: data)) ?? [:]
    }
}
