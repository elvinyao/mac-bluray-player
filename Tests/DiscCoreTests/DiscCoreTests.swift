import DiscCore
import DiscTools
import Foundation
import PlayerEngine
import XCTest

final class DiscCoreTests: XCTestCase {
    // MARK: - C Library Linkage

    func testNativeCLibraryLinkage() {
        let blurayVersion = EnvironmentDoctor.linkedLibBlurayVersion()
        XCTAssertFalse(blurayVersion.isEmpty)
        XCTAssertNotEqual(blurayVersion, "0.0.0")

        let mpvAPI = EnvironmentDoctor.linkedLibMPVAPIVersion()
        XCTAssertFalse(mpvAPI.isEmpty)
        XCTAssertTrue(MPVRuntimeProbe.verifyHandleLifecycle(), "libmpv handle create/destroy must succeed")
    }

    // MARK: - DecryptionBridge (.dylib stripping rule)

    func testDecryptionBridgeStripsDylibSuffixForMakeMKV() {
        let bridge = DecryptionBridge(backend: .makeMKV)
        let env = bridge.resolvedEnvironment()
        XCTAssertEqual(env.libaacsPath, "/Applications/MakeMKV.app/Contents/lib/libmmbd_new")
        XCTAssertEqual(env.libbdplusPath, "/Applications/MakeMKV.app/Contents/lib/libmmbd_new")
        XCTAssertFalse(env.libaacsPath?.hasSuffix(".dylib") ?? true)
    }

    func testDecryptionBridgeStripsDylibSuffixForHomebrewAACS() {
        let bridge = DecryptionBridge(
            backend: .libaacs,
            homebrewAACSPath: "/opt/homebrew/lib/libaacs.dylib",
            homebrewBDPlusPath: "/opt/homebrew/lib/libbdplus.dylib"
        )
        let env = bridge.resolvedEnvironment()
        XCTAssertEqual(env.libaacsPath, "/opt/homebrew/lib/libaacs")
        XCTAssertEqual(env.libbdplusPath, "/opt/homebrew/lib/libbdplus")
    }

    func testDecryptionBridgeNoneUnsetsPaths() {
        let bridge = DecryptionBridge(backend: .none)
        let env = bridge.resolvedEnvironment()
        XCTAssertNil(env.libaacsPath)
        XCTAssertNil(env.libbdplusPath)
    }

    // MARK: - OpticalDriveMonitor Media Classification

    @MainActor
    func testOpticalMediaClassification() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        // 1. Standard Blu-ray (INDX0200)
        let bdRoot = base.appendingPathComponent("bd", isDirectory: true)
        try fm.createDirectory(at: bdRoot.appendingPathComponent("BDMV"), withIntermediateDirectories: true)
        try Data("INDX0200".utf8).write(to: bdRoot.appendingPathComponent("BDMV/index.bdmv"))
        XCTAssertEqual(OpticalDriveMonitor.classifyMedia(at: bdRoot), .bluRay)

        // 2. 4K UHD Blu-ray (INDX0300)
        let uhdRoot = base.appendingPathComponent("uhd", isDirectory: true)
        try fm.createDirectory(at: uhdRoot.appendingPathComponent("BDMV"), withIntermediateDirectories: true)
        try Data("INDX0300".utf8).write(to: uhdRoot.appendingPathComponent("BDMV/index.bdmv"))
        XCTAssertEqual(OpticalDriveMonitor.classifyMedia(at: uhdRoot), .uhdBluRay)

        // 3. DVD-Video (VIDEO_TS)
        let dvdRoot = base.appendingPathComponent("dvd", isDirectory: true)
        try fm.createDirectory(at: dvdRoot.appendingPathComponent("VIDEO_TS"), withIntermediateDirectories: true)
        XCTAssertEqual(OpticalDriveMonitor.classifyMedia(at: dvdRoot), .dvdVideo)

        // 4. Empty directory -> blankDisc
        let blankRoot = base.appendingPathComponent("blank", isDirectory: true)
        try fm.createDirectory(at: blankRoot, withIntermediateDirectories: true)
        XCTAssertEqual(OpticalDriveMonitor.classifyMedia(at: blankRoot), .blankDisc)

        XCTAssertTrue(OpticalDriveMonitor.isOpticalMediaKind("IOBDMedia"))
        XCTAssertTrue(OpticalDriveMonitor.isOpticalMediaKind("IODVDMedia"))
        XCTAssertFalse(OpticalDriveMonitor.isOpticalMediaKind("IOHDIXHDDrive"))
    }

    // MARK: - PlaylistClassifier (Kodi-style Clip Graph & ScreenPass)

    func testPlaylistClassifierJapaneseAnimePlayAllAndEpisodes() {
        let ep1 = PlaylistTitle(
            playlistID: 1,
            durationSeconds: 24 * 60,
            clips: [PlaylistClip(clipID: "00001", durationSeconds: 24 * 60)]
        )
        let ep1Dup = PlaylistTitle(
            playlistID: 11,
            durationSeconds: 24 * 60,
            clips: [PlaylistClip(clipID: "00001", durationSeconds: 24 * 60)]
        )
        let ep2 = PlaylistTitle(
            playlistID: 2,
            durationSeconds: 24 * 60,
            clips: [PlaylistClip(clipID: "00002", durationSeconds: 24 * 60)]
        )
        let ep3 = PlaylistTitle(
            playlistID: 3,
            durationSeconds: 24 * 60,
            clips: [PlaylistClip(clipID: "00003", durationSeconds: 24 * 60)]
        )
        let playAll = PlaylistTitle(
            playlistID: 0,
            durationSeconds: 72 * 60,
            clips: [
                PlaylistClip(clipID: "00001", durationSeconds: 24 * 60),
                PlaylistClip(clipID: "00002", durationSeconds: 24 * 60),
                PlaylistClip(clipID: "00003", durationSeconds: 24 * 60)
            ]
        )
        let ncop = PlaylistTitle(
            playlistID: 90,
            durationSeconds: 90,
            clips: [PlaylistClip(clipID: "00090", durationSeconds: 90)]
        )

        let (classified, screenPass) = PlaylistClassifier.classify([playAll, ep1, ep1Dup, ep2, ep3, ncop])
        XCTAssertFalse(screenPass)
        XCTAssertEqual(classified.count, 5, "Duplicate playlist #11 should be merged into #1")

        let byID = Dictionary(uniqueKeysWithValues: classified.map { ($0.playlistID, $0) })
        XCTAssertEqual(byID[0]?.category, .playAll)
        XCTAssertEqual(byID[1]?.category, .episode)
        XCTAssertEqual(byID[1]?.duplicatePlaylistIDs, [11])
        XCTAssertEqual(byID[2]?.category, .episode)
        XCTAssertEqual(byID[3]?.category, .episode)
        XCTAssertEqual(byID[90]?.category, .extra)
    }

    func testPlaylistClassifierDetectsScreenPassObfuscation() {
        var fakePlaylists: [PlaylistTitle] = []
        for idx in 1...12 {
            // 12 distinct 2-hour playlists reusing shared segment IDs in scrambled orders.
            fakePlaylists.append(
                PlaylistTitle(
                    playlistID: 100 + idx,
                    durationSeconds: 115 * 60,
                    clips: [
                        PlaylistClip(clipID: "00501", durationSeconds: 30 * 60),
                        PlaylistClip(clipID: String(format: "%05d", 500 + idx), durationSeconds: 40 * 60),
                        PlaylistClip(clipID: "00502", durationSeconds: 45 * 60)
                    ]
                )
            )
        }

        let (classified, screenPass) = PlaylistClassifier.classify(fakePlaylists)
        XCTAssertTrue(screenPass)
        XCTAssertTrue(classified.allSatisfy { $0.category == .obfuscated })
    }

    // MARK: - BDMTParser (Japanese metadata + fallback chain)

    func testBDMTParserParsesJapaneseXMLWithNamespaces() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <disclib xmlns="urn:BDA:bdmv;disclib">
          <di:discinfo xmlns:di="urn:BDA:bdmv;discinfo">
            <di:title>
              <di:name>劇場版 テスト作品 Vol.1</di:name>
              <di:numSets>3</di:numSets>
              <di:setNumber>1</di:setNumber>
            </di:title>
            <di:description>
              <di:thumbnail href="cover_640.jpg" size="640x360"/>
              <di:thumbnail href="cover_416.jpg" size="416x240"/>
            </di:description>
          </di:discinfo>
        </disclib>
        """
        let metaDir = URL(fileURLWithPath: "/tmp/BDMV/META/DL", isDirectory: true)
        let parsed = BDMTParser().parse(data: Data(xml.utf8), languageCode: "jpn", metaDirectory: metaDir)

        XCTAssertEqual(parsed?.title, "劇場版 テスト作品 Vol.1")
        XCTAssertEqual(parsed?.languageCode, "jpn")
        XCTAssertEqual(parsed?.setNumber, 1)
        XCTAssertEqual(parsed?.totalSets, 3)
        XCTAssertEqual(parsed?.thumbnails.count, 2)
        XCTAssertEqual(parsed?.thumbnails.first?.filename, "cover_640.jpg")
        XCTAssertEqual(parsed?.thumbnails.first?.resolvedURL?.lastPathComponent, "cover_640.jpg")
    }

    func testBDMTParserFallbackChain() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let metaDir = tempRoot.appendingPathComponent("BDMV/META/DL", isDirectory: true)
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let engXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <disclib xmlns="urn:BDA:bdmv;disclib">
          <di:discinfo xmlns:di="urn:BDA:bdmv;discinfo">
            <di:title><di:name>Concert Live 2026</di:name></di:title>
          </di:discinfo>
        </disclib>
        """
        try Data(engXML.utf8).write(to: metaDir.appendingPathComponent("bdmt_eng.xml"))

        let resolved = BDMTParser().resolveMetadata(discRoot: tempRoot, fallbackVolumeLabel: "BDROM_VOL")
        XCTAssertEqual(resolved.title, "Concert Live 2026")
        XCTAssertEqual(resolved.languageCode, "eng")

        try FileManager.default.removeItem(at: metaDir.appendingPathComponent("bdmt_eng.xml"))
        let fallback = BDMTParser().resolveMetadata(discRoot: tempRoot, fallbackVolumeLabel: "BDROM_VOL")
        XCTAssertEqual(fallback.title, "BDROM_VOL")
        XCTAssertNil(fallback.languageCode)
    }

    // MARK: - DriveSessionCoordinator

    func testDriveSessionCoordinatorExclusiveLeases() async throws {
        let coordinator = DriveSessionCoordinator()
        let lease = try await coordinator.acquire(driveID: "disk4", role: .playing)

        do {
            _ = try await coordinator.acquire(driveID: "disk4", role: .ripping)
            XCTFail("Expected driveBusy error when acquiring second lease on same drive")
        } catch let error as DriveSessionError {
            XCTAssertEqual(error, .driveBusy(driveID: "disk4", currentRole: .playing, requestedRole: .ripping))
        }

        await coordinator.release(lease)
        let ripLease = try await coordinator.acquire(driveID: "disk4", role: .ripping)
        XCTAssertEqual(ripLease.role, .ripping)
    }

    func testVirtualDiskImageFiltering() {
        XCTAssertTrue(DriveSessionCoordinator.isVirtualDiskImage(ioRegistryClass: "IOHDIXHDDrive"))
        XCTAssertTrue(DriveSessionCoordinator.isVirtualDiskImage(deviceModel: "Apple Disk Image Media"))
        XCTAssertFalse(DriveSessionCoordinator.isVirtualDiskImage(ioRegistryClass: "IOBDBlockStorageDevice", deviceModel: "PIONEER BD-RW BDR-XD08"))
    }

    // MARK: - BD-J Java Version Validation

    func testBDJJavaVersionEvaluation() {
        XCTAssertEqual(EnvironmentDoctor.parseJavaMajorVersion(from: "openjdk version \"17.0.13\" 2024-10-15"), 17)
        XCTAssertEqual(EnvironmentDoctor.parseJavaMajorVersion(from: "java version \"1.8.0_421\""), 8)
        XCTAssertEqual(EnvironmentDoctor.parseJavaMajorVersion(from: "openjdk version \"25.0.1\""), 25)

        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(17).severity, .ok)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(11).severity, .ok)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(24).severity, .error)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(25).severity, .error)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(nil).severity, .info)
    }

    // MARK: - DiscBookmarkStore

    func testDeterministicDiscFingerprintAndBookmarkPersistence() throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let playlistDir = tempRoot.appendingPathComponent("BDMV/PLAYLIST", isDirectory: true)
        try FileManager.default.createDirectory(at: playlistDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        try Data("INDX0200".utf8).write(to: tempRoot.appendingPathComponent("BDMV/index.bdmv"))
        try Data("MOBJ0200".utf8).write(to: tempRoot.appendingPathComponent("BDMV/MovieObject.bdmv"))
        try Data("MPLS0200".utf8).write(to: playlistDir.appendingPathComponent("00001.mpls"))

        let id1 = try XCTUnwrap(DiscBookmarkStore.computeFingerprint(for: tempRoot))
        let id2 = try XCTUnwrap(DiscBookmarkStore.computeFingerprint(for: tempRoot))
        XCTAssertEqual(id1, id2)
        XCTAssertEqual(id1.count, 64)

        let storeURL = tempRoot.appendingPathComponent("bookmarks.json")
        let store = DiscBookmarkStore(storageURL: storeURL)
        let saved = DiscBookmark(
            discID: id1,
            playlistID: 1,
            positionSeconds: 1423.5,
            audioTrackID: 2,
            subtitleTrackID: 1,
            subtitleDelaySeconds: -0.25
        )
        try store.save(saved)
        let loaded = store.load(discID: id1)
        XCTAssertEqual(loaded?.playlistID, 1)
        XCTAssertEqual(loaded?.positionSeconds, 1423.5)
        XCTAssertEqual(loaded?.subtitleDelaySeconds, -0.25)
    }

    // MARK: - PlayerEngine & DiscTools Rules

    func testMPVConfigBuilderRules() {
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.bluRayTitleURL(playlistID: 12, discPath: "/Volumes/ANIME_BD"),
            "bd://mpls/12//Volumes/ANIME_BD"
        )
        XCTAssertEqual(MPVPlaybackConfigBuilder.bluRayPlaylistTarget(playlistID: 12), "bd://mpls/12")
        XCTAssertEqual(MPVPlaybackConfigBuilder.bluRayMenuTarget(), "bd://menu")
        XCTAssertEqual(MPVPlaybackConfigBuilder.dvdTarget(), "dvd://")
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.resolvedHardwareDecoder(isInterlaced: false, deinterlaceMode: .off),
            "videotoolbox"
        )
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.resolvedHardwareDecoder(isInterlaced: true, deinterlaceMode: .off),
            "videotoolbox-copy"
        )
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.resolvedHardwareDecoder(isInterlaced: false, deinterlaceMode: .ivtc24p),
            "videotoolbox-copy"
        )
        XCTAssertEqual(MPVPlaybackConfigBuilder.deinterlaceOptions(for: .bob60p).deinterlace, "yes")
        XCTAssertTrue(MPVPlaybackConfigBuilder.deinterlaceOptions(for: .ivtc24p).vf.contains("fieldmatch"))
        XCTAssertFalse(MPVPlaybackConfigBuilder.shouldEnableTargetColorspaceHint(isHDRTransfer: false))
        XCTAssertTrue(MPVPlaybackConfigBuilder.shouldEnableTargetColorspaceHint(isHDRTransfer: true))
    }

    func testMakeMKVAndUDFCommandBuilders() {
        let backupArgs = MakeMKVCommandBuilder.backupArguments(discIndex: 0, outputDirectory: "/tmp/out")
        XCTAssertTrue(backupArgs.contains("--minlength=0"))
        XCTAssertTrue(backupArgs.contains("--decrypt"))
        XCTAssertTrue(backupArgs.contains("disc:0"))

        let udfArgs = UDFMasteringSpec.bluRayNewfsUDFArguments(volumeName: "JP_LIVE_BD", rawDevicePath: "/dev/rdisk7")
        XCTAssertEqual(udfArgs, ["-r", "2.50", "-b", "2048", "--dup-meta-part-file", "-v", "JP_LIVE_BD", "/dev/rdisk7"])
    }
}
