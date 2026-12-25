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

        // Only English metadata present -> should fall back from jpn to eng.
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

        // Remove XML -> should fall back to volume label.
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
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.bluRayMenuURL(discPath: "/Volumes/ANIME_BD"),
            "bd://menu//Volumes/ANIME_BD"
        )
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
