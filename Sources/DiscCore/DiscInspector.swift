import CLibBluray
import Foundation

/// Pure clip-graph classifier inspired by Kodi 22 to deduplicate playlists, separate Japanese
/// anime "Play All" super-playlists from individual episodes, and detect ScreenPass obfuscation.
public enum PlaylistClassifier {
    /// Classifies and sorts raw Blu-ray playlists using clip segment relationships.
    public static func classify(_ rawTitles: [PlaylistTitle]) -> (titles: [PlaylistTitle], screenPassSuspected: Bool) {
        guard !rawTitles.isEmpty else {
            return ([], false)
        }

        // 1. Deduplicate playlists with identical ordered clip sequences (including inTimeSeconds so
        // equal-length episodes sharing a single .m2ts file never collide).
        var groupedBySignature: [String: [PlaylistTitle]] = [:]
        var signatureOrder: [String] = []
        for title in rawTitles.sorted(by: { $0.playlistID < $1.playlistID }) {
            let sig: String
            if title.clips.isEmpty {
                sig = "empty-\(title.playlistID)"
            } else {
                sig = title.clips.map { clip in
                    "\(clip.clipID):\(Int(clip.inTimeSeconds.rounded())):\(Int(clip.durationSeconds.rounded()))"
                }.joined(separator: "|")
            }
            if groupedBySignature[sig] == nil {
                signatureOrder.append(sig)
                groupedBySignature[sig] = []
            }
            groupedBySignature[sig]?.append(title)
        }

        let uniqueTitles: [PlaylistTitle] = signatureOrder.compactMap { sig in
            guard let group = groupedBySignature[sig], let primary = group.first else { return nil }
            let duplicates = group.dropFirst().map(\.playlistID)
            return PlaylistTitle(
                id: primary.id,
                playlistID: primary.playlistID,
                durationSeconds: primary.durationSeconds,
                category: primary.category,
                videoSummary: primary.videoSummary,
                isInterlaced: primary.isInterlaced,
                isUHD: primary.isUHD,
                clips: primary.clips,
                chapters: primary.chapters,
                audioTracks: primary.audioTracks,
                subtitleTracks: primary.subtitleTracks,
                duplicatePlaylistIDs: duplicates
            )
        }

        // 2. Detect ScreenPass obfuscation: >= 10 distinct feature-length (>= 45 min) playlists
        // sharing overlapping clip IDs (common on Lionsgate/certain movie discs).
        let featureLengthTitles = uniqueTitles.filter { $0.durationSeconds >= 45 * 60 }
        let screenPassSuspected: Bool = {
            guard featureLengthTitles.count >= 10 else { return false }
            var clipFrequency: [String: Int] = [:]
            for title in featureLengthTitles {
                for clipID in Set(title.clips.map(\.clipID)) {
                    clipFrequency[clipID, default: 0] += 1
                }
            }
            return clipFrequency.values.contains { $0 >= 5 }
        }()

        if screenPassSuspected {
            let marked = uniqueTitles.map { title -> PlaylistTitle in
                let category: TitleCategory = title.durationSeconds >= 45 * 60 ? .obfuscated : .extra
                return title.withCategory(category)
            }
            return (sortForDisplay(marked), true)
        }

        // 3. Identify "Play All" super-playlists whose clip ranges cover >= 2 shorter constituent
        // playlists whose clip-range sets are pairwise disjoint (prevents misclassifying
        // seamless-branching Extended Cuts supersetting overlapping alternate cuts as Play All).
        var playAllIDs = Set<Int>()
        var episodeIDs = Set<Int>()

        for candidate in uniqueTitles where !candidate.clips.isEmpty {
            let constituentCandidates = uniqueTitles.filter { other in
                other.playlistID != candidate.playlistID &&
                !other.clips.isEmpty &&
                (other.clips.count < candidate.clips.count || other.durationSeconds + 60 < candidate.durationSeconds) &&
                other.durationSeconds >= 8 * 60 &&
                isClipRangeSubset(constituent: other, of: candidate)
            }.sorted { lhs, rhs in
                if lhs.durationSeconds != rhs.durationSeconds {
                    return lhs.durationSeconds > rhs.durationSeconds
                }
                return lhs.playlistID < rhs.playlistID
            }

            var disjointConstituents: [PlaylistTitle] = []
            for ep in constituentCandidates {
                if disjointConstituents.allSatisfy({ !playlistsOverlap($0, ep) }) {
                    disjointConstituents.append(ep)
                }
            }

            if disjointConstituents.count >= 2 {
                playAllIDs.insert(candidate.playlistID)
                for ep in disjointConstituents {
                    episodeIDs.insert(ep.playlistID)
                }
            }
        }

        // 4. Also cluster standalone recurring TV/anime episodes (15–65 min, >= 2 titles within ±25% duration).
        let remainingCandidates = uniqueTitles.filter {
            !playAllIDs.contains($0.playlistID) && $0.durationSeconds >= 15 * 60 && $0.durationSeconds <= 65 * 60
        }
        if episodeIDs.isEmpty && remainingCandidates.count >= 2 {
            for title in remainingCandidates {
                let peers = remainingCandidates.filter { other in
                    abs(other.durationSeconds - title.durationSeconds) <= title.durationSeconds * 0.25
                }
                if peers.count >= 2 {
                    episodeIDs.insert(title.playlistID)
                }
            }
        }

        // 5. Find single longest main feature when not an episode disc (or alongside extras).
        let nonPlayAllNonEpisode = uniqueTitles.filter {
            !playAllIDs.contains($0.playlistID) && !episodeIDs.contains($0.playlistID)
        }
        let mainFeatureID: Int? = nonPlayAllNonEpisode
            .filter { $0.durationSeconds >= 40 * 60 }
            .max(by: { $0.durationSeconds < $1.durationSeconds })?
            .playlistID

        let classified = uniqueTitles.map { title -> PlaylistTitle in
            let category: TitleCategory
            if playAllIDs.contains(title.playlistID) {
                category = .playAll
            } else if episodeIDs.contains(title.playlistID) {
                category = .episode
            } else if title.playlistID == mainFeatureID {
                category = .mainFeature
            } else {
                category = .extra
            }
            return title.withCategory(category)
        }

        return (sortForDisplay(classified), false)
    }

    private static func clipEffectiveEnd(_ clip: PlaylistClip) -> Double {
        if clip.outTimeSeconds > clip.inTimeSeconds {
            return clip.outTimeSeconds
        }
        return clip.inTimeSeconds + max(0, clip.durationSeconds)
    }

    private static func isClipRangeSubset(constituent: PlaylistTitle, of candidate: PlaylistTitle) -> Bool {
        for clip in constituent.clips {
            let clipStart = clip.inTimeSeconds
            let clipEnd = clipEffectiveEnd(clip)
            let covered = candidate.clips.contains { cand in
                guard cand.clipID == clip.clipID else { return false }
                let candStart = cand.inTimeSeconds
                let candEnd = clipEffectiveEnd(cand)
                if clipEnd <= clipStart || candEnd <= candStart {
                    return true
                }
                return candStart <= (clipStart + 1.0) && candEnd >= (clipEnd - 1.0)
            }
            if !covered {
                return false
            }
        }
        return true
    }

    private static func clipsOverlap(_ a: PlaylistClip, _ b: PlaylistClip) -> Bool {
        guard a.clipID == b.clipID else { return false }
        let aEnd = clipEffectiveEnd(a)
        let bEnd = clipEffectiveEnd(b)
        if aEnd <= a.inTimeSeconds || bEnd <= b.inTimeSeconds {
            return true
        }
        return (a.inTimeSeconds + 0.5) < bEnd && (b.inTimeSeconds + 0.5) < aEnd
    }

    private static func playlistsOverlap(_ a: PlaylistTitle, _ b: PlaylistTitle) -> Bool {
        for clipA in a.clips {
            for clipB in b.clips where clipsOverlap(clipA, clipB) {
                return true
            }
        }
        return false
    }

    private static func sortForDisplay(_ titles: [PlaylistTitle]) -> [PlaylistTitle] {
        func rank(_ category: TitleCategory) -> Int {
            switch category {
            case .mainFeature: return 0
            case .episode: return 1
            case .playAll: return 2
            case .obfuscated: return 3
            case .extra: return 4
            }
        }

        return titles.sorted { lhs, rhs in
            let r1 = rank(lhs.category)
            let r2 = rank(rhs.category)
            if r1 != r2 { return r1 < r2 }
            if lhs.category == .episode {
                return lhs.playlistID < rhs.playlistID
            }
            if lhs.durationSeconds != rhs.durationSeconds {
                return lhs.durationSeconds > rhs.durationSeconds
            }
            return lhs.playlistID < rhs.playlistID
        }
    }
}

private extension PlaylistTitle {
    func withCategory(_ newCategory: TitleCategory) -> PlaylistTitle {
        PlaylistTitle(
            id: id,
            playlistID: playlistID,
            durationSeconds: durationSeconds,
            category: newCategory,
            videoSummary: videoSummary,
            isInterlaced: isInterlaced,
            isUHD: isUHD,
            clips: clips,
            chapters: chapters,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            duplicatePlaylistIDs: duplicatePlaylistIDs
        )
    }
}

/// Inspects mounted Blu-ray volumes, local `BDMV` / `VIDEO_TS` folders, and `.iso` images
/// using `libbluray` (with `DecryptionBridge` applied before `bd_open`) and `BDMTParser`.
public struct DiscInspector: Sendable {
    public let decryptionBridge: DecryptionBridge
    public let region: BluRayRegion

    public init(
        decryptionBridge: DecryptionBridge = DecryptionBridge(),
        region: BluRayRegion = .regionA
    ) {
        self.decryptionBridge = decryptionBridge
        self.region = region
    }

    /// Normalizes a direct `BDMV/` or `VIDEO_TS/` folder selection up to its parent disc root directory.
    public static func normalizedDiscRootURL(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let name = standardized.lastPathComponent.uppercased()
        if name == "BDMV" || name == "VIDEO_TS" {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDir), isDir.boolValue {
                return standardized.deletingLastPathComponent()
            }
        }
        return standardized
    }

    /// Inspects the leading sectors (up to 2 MB) of an `.iso` image to distinguish Blu-ray vs DVD-Video.
    public static func detectISOMediaType(at isoURL: URL) -> MediaType {
        guard let handle = try? FileHandle(forReadingFrom: isoURL),
              let probeData = try? handle.read(upToCount: 2 * 1024 * 1024),
              !probeData.isEmpty else {
            return .unknown
        }
        try? handle.close()

        let bdmvASCII = Data("BDMV".utf8)
        let bdmvUTF16BE = Data([0x00, 0x42, 0x00, 0x44, 0x00, 0x4D, 0x00, 0x56])
        let indx0300 = Data("INDX0300".utf8)
        let videoTSASCII = Data("VIDEO_TS".utf8)
        let videoTSUTF16BE = Data([
            0x00, 0x56, 0x00, 0x49, 0x00, 0x44, 0x00, 0x45,
            0x00, 0x4F, 0x00, 0x5F, 0x00, 0x54, 0x00, 0x53
        ])
        let dvdVMG = Data("DVDVIDEO-VMG".utf8)

        let hasBDMV = probeData.range(of: bdmvASCII) != nil || probeData.range(of: bdmvUTF16BE) != nil
        if hasBDMV {
            return probeData.range(of: indx0300) != nil ? .uhdBluRay : .bluRay
        }
        let hasDVD = probeData.range(of: videoTSASCII) != nil
            || probeData.range(of: videoTSUTF16BE) != nil
            || probeData.range(of: dvdVMG) != nil
        if hasDVD {
            return .dvdVideo
        }
        return .unknown
    }

    /// Inspects a disc mount point, BDMV/VIDEO_TS folder, or ISO image off the main thread.
    /// Applies `LIBAACS_PATH` / `LIBBDPLUS_PATH` safely on `@MainActor` before entering `Task.detached`.
    public func inspect(sourceURL: URL) async -> DiscInspectionResult {
        await MainActor.run {
            decryptionBridge.applyToProcess()
        }
        return await Task.detached(priority: .userInitiated) {
            inspectSync(sourceURL: sourceURL)
        }.value
    }

    private func inspectSync(sourceURL: URL) -> DiscInspectionResult {
        let normalizedURL = Self.normalizedDiscRootURL(for: sourceURL)
        let isISO = normalizedURL.pathExtension.lowercased() == "iso"
        let fallbackName = normalizedURL.deletingPathExtension().lastPathComponent
        let mediaType: MediaType = isISO
            ? Self.detectISOMediaType(at: normalizedURL)
            : OpticalDriveMonitor.classifyMedia(at: normalizedURL)

        if mediaType == .dvdVideo {
            let discID = DiscBookmarkStore.computeFingerprint(for: normalizedURL)
            let dvdTitle = PlaylistTitle(
                playlistID: 0,
                durationSeconds: 0,
                category: .mainFeature,
                videoSummary: isISO ? "DVD-Video (ISO)" : "DVD-Video (VIDEO_TS)"
            )
            return DiscInspectionResult(
                sourceURL: normalizedURL,
                mediaType: .dvdVideo,
                metadata: DiscMetadata(title: fallbackName),
                discID: discID,
                titles: [dvdTitle],
                warningMessage: "Note: Stock Homebrew libmpv omits libdvdnav; run scripts/build-deps.sh for full dvd:// playback."
            )
        }

        let bdmtMetadata = isISO
            ? DiscMetadata(title: fallbackName)
            : BDMTParser().resolveMetadata(discRoot: normalizedURL, fallbackVolumeLabel: fallbackName)

        guard let bd = bd_open(normalizedURL.path, nil) else {
            return DiscInspectionResult(
                sourceURL: normalizedURL,
                mediaType: mediaType,
                metadata: bdmtMetadata,
                discID: DiscBookmarkStore.computeFingerprint(for: normalizedURL),
                titles: [],
                warningMessage: "libbluray could not open '\(normalizedURL.lastPathComponent)'. Verify Removable Volumes permission or decryption setup."
            )
        }
        defer { bd_close(bd) }

        // Configure software region (default Region A for Japan) and Japanese menu language preference.
        bd_set_player_setting(bd, UInt32(BLURAY_PLAYER_SETTING_REGION_CODE.rawValue), region.libblurayMask)
        bd_set_player_setting_str(bd, UInt32(BLURAY_PLAYER_SETTING_MENU_LANG.rawValue), "jpn")

        // Read disc-level encryption, AACS error code, and AACS disc ID.
        var blurayDetected = true
        var aacsDetected = false
        var aacsHandled = true
        var aacsErrorCode: Int32?
        var bdplusDetected = false
        var bdplusHandled = true
        var bdjDetected = false
        var aacsDiscIDHex: String?

        if let infoPtr = bd_get_disc_info(bd) {
            let info = infoPtr.pointee
            blurayDetected = info.bluray_detected != 0
            aacsDetected = info.aacs_detected != 0
            aacsHandled = info.aacs_handled != 0
            if info.aacs_error_code != 0 {
                aacsErrorCode = info.aacs_error_code
            }
            bdplusDetected = info.bdplus_detected != 0
            bdplusHandled = info.bdplus_handled != 0
            bdjDetected = info.bdj_detected != 0

            let discIDBytes = withUnsafeBytes(of: info.disc_id) { Array($0) }
            if discIDBytes.contains(where: { $0 != 0 }) {
                aacsDiscIDHex = discIDBytes.map { String(format: "%02x", $0) }.joined()
            }
        }

        if isISO && !blurayDetected {
            return DiscInspectionResult(
                sourceURL: normalizedURL,
                mediaType: mediaType == .unknown ? .dataDisc : mediaType,
                metadata: bdmtMetadata,
                discID: DiscBookmarkStore.computeFingerprint(for: normalizedURL),
                titles: [],
                warningMessage: "No Blu-ray BDMV structure found inside '\(normalizedURL.lastPathComponent)'."
            )
        }

        // Merge libbluray bd_get_meta() if BDMTParser only had the fallback volume label.
        var finalMetadata = bdmtMetadata
        if finalMetadata.languageCode == nil, let metaPtr = bd_get_meta(bd) {
            let meta = metaPtr.pointee
            if let cName = meta.di_name {
                let parsedName = String(cString: cName).trimmingCharacters(in: .whitespacesAndNewlines)
                if !parsedName.isEmpty {
                    let lang = withUnsafeBytes(of: meta.language_code) { raw -> String in
                        let bytes = raw.prefix(3).filter { $0 != 0 }
                        return String(bytes: bytes, encoding: .ascii) ?? ""
                    }
                    finalMetadata = DiscMetadata(
                        title: parsedName,
                        languageCode: lang.isEmpty ? nil : lang,
                        setNumber: meta.di_set_number > 0 ? Int(meta.di_set_number) : nil,
                        totalSets: meta.di_num_sets > 0 ? Int(meta.di_num_sets) : nil,
                        thumbnails: finalMetadata.thumbnails
                    )
                }
            }
        }

        // Enumerate all playlists >= 10s via TITLES_ALL so libbluray never drops Play All or
        // ScreenPass playlists before PlaylistClassifier runs its clip-graph analysis.
        let titleCount = bd_get_titles(bd, UInt8(TITLES_ALL), 10)
        var rawTitles: [PlaylistTitle] = []
        var anyUHD = mediaType == .uhdBluRay

        for idx in 0..<titleCount {
            guard let titlePtr = bd_get_title_info(bd, idx, 0) else { continue }
            defer { bd_free_title_info(titlePtr) }
            let info = titlePtr.pointee

            let durationSeconds = Double(info.duration) / 90_000.0
            let playlistID = Int(info.playlist)

            var clips: [PlaylistClip] = []
            var videoSummary = ""
            var isInterlaced = false
            var isUHD = false
            var audioTracks: [MediaTrack] = []
            var subtitleTracks: [MediaTrack] = []

            if let clipsPtr = info.clips, info.clip_count > 0 {
                let clipCount = Int(info.clip_count)
                var primaryClipIdx = 0
                var longestClipDuration: Double = -1

                for cIdx in 0..<clipCount {
                    let clip = clipsPtr[cIdx]
                    let clipID = withUnsafeBytes(of: clip.clip_id) { raw -> String in
                        let bytes = raw.prefix(while: { $0 != 0 })
                        return String(bytes: bytes, encoding: .ascii) ?? "\(cIdx)"
                    }
                    let inTimeSeconds = Double(clip.in_time) / 90_000.0
                    let outTimeSeconds = Double(clip.out_time) / 90_000.0
                    let clipDur = clip.out_time >= clip.in_time
                        ? Double(clip.out_time - clip.in_time) / 90_000.0
                        : 0
                    clips.append(
                        PlaylistClip(
                            clipID: clipID,
                            durationSeconds: clipDur,
                            inTimeSeconds: inTimeSeconds,
                            outTimeSeconds: outTimeSeconds
                        )
                    )

                    // Prefer the longest clip with video streams (avoids short studio intros on seamless-branching discs).
                    if clip.video_stream_count > 0, clipDur > longestClipDuration {
                        longestClipDuration = clipDur
                        primaryClipIdx = cIdx
                    }
                    // Scan all clips so UHD flag is never missed if clip 0 is an SDR intro.
                    if let vPtr = clip.video_streams, clip.video_stream_count > 0 {
                        let (_, _, clipUHD) = describeVideoStream(vPtr[0])
                        if clipUHD {
                            isUHD = true
                            anyUHD = true
                        }
                    }
                }

                let primaryClip = clipsPtr[primaryClipIdx]
                if let vPtr = primaryClip.video_streams, primaryClip.video_stream_count > 0 {
                    let (summary, interlaced, uhd) = describeVideoStream(vPtr[0])
                    videoSummary = summary
                    isInterlaced = interlaced
                    if uhd {
                        isUHD = true
                        anyUHD = true
                    }
                }
                if let aPtr = primaryClip.audio_streams, primaryClip.audio_stream_count > 0 {
                    for aIdx in 0..<Int(primaryClip.audio_stream_count) {
                        let a = aPtr[aIdx]
                        audioTracks.append(
                            MediaTrack(
                                id: aIdx + 1,
                                kind: .audio,
                                codec: describeAudioCodec(a.coding_type),
                                language: extractLang(a.lang)
                            )
                        )
                    }
                }
                if let sPtr = primaryClip.pg_streams, primaryClip.pg_stream_count > 0 {
                    for sIdx in 0..<Int(primaryClip.pg_stream_count) {
                        let s = sPtr[sIdx]
                        subtitleTracks.append(
                            MediaTrack(
                                id: sIdx + 1,
                                kind: .subtitle,
                                codec: "PGS",
                                language: extractLang(s.lang)
                            )
                        )
                    }
                }
            }

            var chapters: [ChapterMarker] = []
            if let chPtr = info.chapters, info.chapter_count > 0 {
                for chIdx in 0..<Int(info.chapter_count) {
                    let ch = chPtr[chIdx]
                    chapters.append(
                        ChapterMarker(
                            id: chIdx + 1,
                            title: "Chapter \(chIdx + 1)",
                            startSeconds: Double(ch.start) / 90_000.0,
                            durationSeconds: Double(ch.duration) / 90_000.0
                        )
                    )
                }
            }

            rawTitles.append(
                PlaylistTitle(
                    playlistID: playlistID,
                    durationSeconds: durationSeconds,
                    videoSummary: videoSummary,
                    isInterlaced: isInterlaced,
                    isUHD: isUHD,
                    clips: clips,
                    chapters: chapters,
                    audioTracks: audioTracks,
                    subtitleTracks: subtitleTracks
                )
            )
        }

        let (classifiedTitles, screenPassSuspected) = PlaylistClassifier.classify(rawTitles)
        let resolvedDiscID = aacsDiscIDHex ?? DiscBookmarkStore.computeFingerprint(for: normalizedURL)

        var warning: String?
        if aacsDetected && !aacsHandled {
            let codeNote = aacsErrorCode.map { " (AACS error \($0))" } ?? ""
            warning = "AACS decryption failed\(codeNote). Open Environment Doctor to verify MakeMKV (libmmbd_new) or KEYDB.cfg."
        } else if bdplusDetected && !bdplusHandled {
            warning = "BD+ decryption failed. MakeMKV (libmmbd_new) is strongly recommended for BD+ commercial discs."
        } else if screenPassSuspected {
            warning = "Suspected ScreenPass playlist obfuscation detected. Verify the main feature playlist or use Menu Mode (Phase 4)."
        }

        return DiscInspectionResult(
            sourceURL: normalizedURL,
            mediaType: anyUHD ? .uhdBluRay : .bluRay,
            metadata: finalMetadata,
            discID: resolvedDiscID,
            titles: classifiedTitles,
            aacsDetected: aacsDetected,
            aacsHandled: aacsHandled,
            aacsErrorCode: aacsErrorCode,
            bdplusDetected: bdplusDetected,
            bdplusHandled: bdplusHandled,
            bdjDetected: bdjDetected,
            screenPassSuspected: screenPassSuspected,
            warningMessage: warning
        )
    }

    private func extractLang(_ tuple: (UInt8, UInt8, UInt8, UInt8)) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix(3).filter { $0 != 0 }
            return String(bytes: bytes, encoding: .ascii) ?? ""
        }
    }

    private func describeVideoStream(_ stream: BLURAY_STREAM_INFO) -> (summary: String, isInterlaced: Bool, isUHD: Bool) {
        let codec: String
        switch Int32(stream.coding_type) {
        case Int32(BLURAY_STREAM_TYPE_VIDEO_HEVC.rawValue): codec = "HEVC"
        case Int32(BLURAY_STREAM_TYPE_VIDEO_H264.rawValue): codec = "H.264"
        case Int32(BLURAY_STREAM_TYPE_VIDEO_VC1.rawValue): codec = "VC-1"
        case Int32(BLURAY_STREAM_TYPE_VIDEO_MPEG2.rawValue): codec = "MPEG-2"
        default: codec = "Video"
        }

        let format: String
        var interlaced = false
        var uhd = false
        switch Int32(stream.format) {
        case Int32(BLURAY_VIDEO_FORMAT_2160P.rawValue): format = "2160p"; uhd = true
        case Int32(BLURAY_VIDEO_FORMAT_1080P.rawValue): format = "1080p"
        case Int32(BLURAY_VIDEO_FORMAT_1080I.rawValue): format = "1080i"; interlaced = true
        case Int32(BLURAY_VIDEO_FORMAT_720P.rawValue): format = "720p"
        case Int32(BLURAY_VIDEO_FORMAT_480P.rawValue): format = "480p"
        case Int32(BLURAY_VIDEO_FORMAT_480I.rawValue): format = "480i"; interlaced = true
        case Int32(BLURAY_VIDEO_FORMAT_576P.rawValue): format = "576p"
        case Int32(BLURAY_VIDEO_FORMAT_576I.rawValue): format = "576i"; interlaced = true
        default: format = ""
        }

        let summary = [format, codec].filter { !$0.isEmpty }.joined(separator: " ")
        return (summary, interlaced, uhd)
    }

    private func describeAudioCodec(_ codingType: UInt8) -> String {
        switch Int32(codingType) {
        case Int32(BLURAY_STREAM_TYPE_AUDIO_LPCM.rawValue): return "LPCM"
        case Int32(BLURAY_STREAM_TYPE_AUDIO_TRUHD.rawValue): return "TrueHD"
        case Int32(BLURAY_STREAM_TYPE_AUDIO_DTSHD_MASTER.rawValue): return "DTS-HD MA"
        case Int32(BLURAY_STREAM_TYPE_AUDIO_DTSHD.rawValue): return "DTS-HD"
        case Int32(BLURAY_STREAM_TYPE_AUDIO_DTS.rawValue): return "DTS"
        case Int32(BLURAY_STREAM_TYPE_AUDIO_AC3PLUS.rawValue): return "E-AC-3"
        case Int32(BLURAY_STREAM_TYPE_AUDIO_AC3.rawValue): return "AC-3"
        default: return "Audio"
        }
    }
}
