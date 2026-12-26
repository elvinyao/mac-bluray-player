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
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(8).severity, .warning)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(17, architectures: [.arm64]).severity, .ok)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(17, architectures: [.x86_64]).severity, .error)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJJavaVersion(17, architectures: []).severity, .error)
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

        // Direct BDMV/ subdirectory selection normalizes to the same fingerprint as the parent disc root.
        let bdmvSubdir = tempRoot.appendingPathComponent("BDMV", isDirectory: true)
        XCTAssertEqual(DiscInspector.normalizedDiscRootURL(for: bdmvSubdir).path, tempRoot.standardizedFileURL.path)
        XCTAssertEqual(DiscBookmarkStore.computeFingerprint(for: bdmvSubdir), id1)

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

    // MARK: - P0/P1 Regression Tests (ProcessRunner, BDJ, DecryptionBridge, OpticalDriveMonitor, PlaylistClassifier, BDMT, ISO)

    func testProcessRunnerSeparateStderrAndStreamingSafety() async {
        let capture = await ProcessRunner.runCapture(
            executable: "/bin/sh",
            arguments: ["-c", "echo STDOUT_ONLY; echo STDERR_ONLY >&2"],
            timeoutSeconds: 5.0,
            mergeStderr: false
        )
        XCTAssertNil(capture.launchError)
        XCTAssertEqual(capture.exitCode, 0)
        XCTAssertEqual(capture.outputString.trimmingCharacters(in: .whitespacesAndNewlines), "STDOUT_ONLY")
        XCTAssertEqual(capture.stderrString.trimmingCharacters(in: .whitespacesAndNewlines), "STDERR_ONLY")

        // Streaming timeout must promptly kill hung child and report timedOut == true.
        let timeoutStart = Date()
        let timeoutResult = await ProcessRunner.runStreaming(
            executable: "/bin/sleep",
            arguments: ["10"],
            timeoutSeconds: 0.3
        ) { _ in }
        XCTAssertTrue(timeoutResult.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(timeoutStart), 4.0)

        // Grandchild keeping stdout FD open must not cause runStreaming to hang indefinitely.
        let grandchildStart = Date()
        let grandchildResult = await ProcessRunner.runStreaming(
            executable: "/bin/sh",
            arguments: ["-c", "echo PARENT_DONE; (sleep 3) &"]
        ) { _ in }
        XCTAssertEqual(grandchildResult.exitCode, 0)
        XCTAssertLessThan(Date().timeIntervalSince(grandchildStart), 2.5)

        // Cancellation handle must escalate SIGTERM -> SIGKILL when child ignores SIGTERM.
        let cancelHandle = ProcessCancellationHandle()
        let cancelStart = Date()
        Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            cancelHandle.cancel()
        }
        let cancelResult = await ProcessRunner.runStreaming(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' TERM; echo IGNORING_TERM; sleep 6"],
            cancellation: cancelHandle
        ) { _ in }
        XCTAssertTrue(cancelHandle.isCancelled)
        XCTAssertNotEqual(cancelResult.exitCode, 0)
        XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 5.0)
    }

    @MainActor
    func testDecryptionBridgeArm64ValidationGuardsExistingDylibs() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer {
            DecryptionBridge(backend: .none).applyToProcess()
            try? FileManager.default.removeItem(at: tmpDir)
        }

        let arm64Dylib = tmpDir.appendingPathComponent("libgood.dylib")
        let x86Dylib = tmpDir.appendingPathComponent("libbad_x86.dylib")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]).write(to: arm64Dylib)
        try Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01]).write(to: x86Dylib)

        let goodBridge = DecryptionBridge(backend: .makeMKV, makeMKVLibraryPath: arm64Dylib.path)
        XCTAssertTrue(goodBridge.validateArm64())
        goodBridge.applyToProcess()
        XCTAssertEqual(ProcessRunner.environmentSnapshot()["LIBAACS_PATH"], DecryptionBridge.stripDylibSuffix(arm64Dylib.path))

        let badBridge = DecryptionBridge(backend: .makeMKV, makeMKVLibraryPath: x86Dylib.path)
        XCTAssertFalse(badBridge.validateArm64())
        badBridge.applyToProcess()
        XCTAssertNil(ProcessRunner.environmentSnapshot()["LIBAACS_PATH"], "Existing x86_64-only dylib must not be bridged")
    }

    func testBDJEnvironmentBridgeRequiresSameDirectoryAndSinglePathCP() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dirA = root.appendingPathComponent("dirA", isDirectory: true)
        let dirB = root.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Split across two directories must NEVER report complete.
        try Data().write(to: dirA.appendingPathComponent("libbluray-j2se-1.3.4.jar"))
        try Data().write(to: dirB.appendingPathComponent("libbluray-awt-j2se-1.4.0.jar"))
        let splitBridge = BDJEnvironmentBridge(searchDirectories: [dirA.path, dirB.path])
        let splitStatus = splitBridge.discoverJars()
        XCTAssertFalse(splitStatus.isComplete)
        XCTAssertNil(splitStatus.libblurayCPPath)
        XCTAssertNil(splitStatus.classpath)

        // Co-located pair in dirB -> single-path LIBBLURAY_CP (j2seJarPath, zero ':').
        try Data().write(to: dirB.appendingPathComponent("libbluray-j2se-1.4.0.jar"))
        let completeStatus = splitBridge.discoverJars()
        XCTAssertTrue(completeStatus.isComplete)
        XCTAssertEqual(completeStatus.libblurayCPPath, "\(dirB.path)/libbluray-j2se-1.4.0.jar")
        XCTAssertEqual(completeStatus.classpath, "\(dirB.path)/libbluray-j2se-1.4.0.jar")
        XCTAssertFalse(completeStatus.libblurayCPPath?.contains(":") ?? true)
    }

    func testOpticalDriveMonitorWholeDiskUDFUnmountAndVirtualImageFiltering() {
        XCTAssertTrue(DriveSessionCoordinator.isVirtualDiskImage(protocolName: "Virtual Interface"))
        XCTAssertTrue(DriveSessionCoordinator.isVirtualDiskImage(devicePath: "IOService:/AppleARMPE/AppleDiskImageController/AppleDiskImageDevice"))

        var table: [String: OpticalDrive] = [:]

        // Non-optical volume with BDMV preclassification must be rejected.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "disk3s1",
                isRemoval: false,
                mediaKind: "IOMedia",
                vendor: "Samsung",
                model: "Portable SSD",
                mountPath: "/Volumes/SSD_BACKUP",
                volumeName: "SSD_BACKUP",
                preclassifiedMediaType: .bluRay
            ),
            to: &table
        )
        XCTAssertTrue(table.isEmpty, "Non-optical volumes must never enter optical drives table")

        // DiskImages2 Virtual Interface staging DMG must be rejected even if mediaKind is spoofed.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "disk9",
                isRemoval: false,
                mediaKind: "IOBDMedia",
                protocolName: "Virtual Interface",
                mountPath: "/Volumes/STAGING_BD",
                preclassifiedMediaType: .bluRay
            ),
            to: &table
        )
        XCTAssertTrue(table.isEmpty)

        // Whole-disk UDF mount with `/dev/` prefix normalizes cleanly (`isSlice == false`).
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "/dev/disk4",
                isRemoval: false,
                mediaKind: "IOBDMedia",
                vendor: "PIONEER",
                model: "BDR-XD08U",
                mountPath: "/Volumes/BD_UDF",
                volumeName: "BD_UDF",
                preclassifiedMediaType: .bluRay
            ),
            to: &table
        )
        XCTAssertEqual(table["disk4"]?.mountPath, "/Volumes/BD_UDF")
        XCTAssertEqual(table["disk4"]?.mountedBSDName, "disk4")

        // Whole-disk UDF unmount (non-removal update with mountPath == nil) must clear stale mount metadata.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "disk4",
                isRemoval: false,
                mediaKind: "IOBDMedia",
                vendor: "PIONEER",
                model: "BDR-XD08U",
                mountPath: nil,
                volumeName: nil,
                preclassifiedMediaType: .blankDisc
            ),
            to: &table
        )
        XCTAssertEqual(table.count, 1)
        XCTAssertNil(table["disk4"]?.mountPath)
        XCTAssertNil(table["disk4"]?.volumeName)
        XCTAssertEqual(table["disk4"]?.mediaType, .blankDisc)
    }

    func testPlaylistClassifierSharedM2TSInTimesAndSeamlessBranchingExtendedCut() {
        // 1. Equal-length episodes sharing one .m2ts with distinct inTimeSeconds must not collide.
        let ep1 = PlaylistTitle(
            playlistID: 1,
            durationSeconds: 24 * 60,
            clips: [PlaylistClip(clipID: "00001", durationSeconds: 24 * 60, inTimeSeconds: 0, outTimeSeconds: 24 * 60)]
        )
        let ep2 = PlaylistTitle(
            playlistID: 2,
            durationSeconds: 24 * 60,
            clips: [PlaylistClip(clipID: "00001", durationSeconds: 24 * 60, inTimeSeconds: 24 * 60, outTimeSeconds: 48 * 60)]
        )
        let playAll = PlaylistTitle(
            playlistID: 0,
            durationSeconds: 48 * 60,
            clips: [
                PlaylistClip(clipID: "00001", durationSeconds: 24 * 60, inTimeSeconds: 0, outTimeSeconds: 24 * 60),
                PlaylistClip(clipID: "00001", durationSeconds: 24 * 60, inTimeSeconds: 24 * 60, outTimeSeconds: 48 * 60)
            ]
        )
        let (epClassified, epScreenPass) = PlaylistClassifier.classify([playAll, ep1, ep2])
        XCTAssertFalse(epScreenPass)
        XCTAssertEqual(epClassified.count, 3, "Episodes sharing one .m2ts at different in_time must stay distinct")
        let epByID = Dictionary(uniqueKeysWithValues: epClassified.map { ($0.playlistID, $0) })
        XCTAssertEqual(epByID[0]?.category, .playAll)
        XCTAssertEqual(epByID[1]?.category, .episode)
        XCTAssertEqual(epByID[2]?.category, .episode)

        // 2. Seamless-branching Extended Cut supersetting overlapping alternate cuts must be .mainFeature, NOT .playAll.
        let theatrical = PlaylistTitle(
            playlistID: 10,
            durationSeconds: 110 * 60,
            clips: [
                PlaylistClip(clipID: "00001", durationSeconds: 40 * 60),
                PlaylistClip(clipID: "00002", durationSeconds: 30 * 60),
                PlaylistClip(clipID: "00003", durationSeconds: 10 * 60),
                PlaylistClip(clipID: "00005", durationSeconds: 30 * 60)
            ]
        )
        let directors = PlaylistTitle(
            playlistID: 11,
            durationSeconds: 115 * 60,
            clips: [
                PlaylistClip(clipID: "00001", durationSeconds: 40 * 60),
                PlaylistClip(clipID: "00002", durationSeconds: 30 * 60),
                PlaylistClip(clipID: "00004", durationSeconds: 15 * 60),
                PlaylistClip(clipID: "00005", durationSeconds: 30 * 60)
            ]
        )
        let extended = PlaylistTitle(
            playlistID: 12,
            durationSeconds: 125 * 60,
            clips: [
                PlaylistClip(clipID: "00001", durationSeconds: 40 * 60),
                PlaylistClip(clipID: "00002", durationSeconds: 30 * 60),
                PlaylistClip(clipID: "00003", durationSeconds: 10 * 60),
                PlaylistClip(clipID: "00004", durationSeconds: 15 * 60),
                PlaylistClip(clipID: "00005", durationSeconds: 30 * 60)
            ]
        )
        let (cutClassified, _) = PlaylistClassifier.classify([theatrical, directors, extended])
        let cutByID = Dictionary(uniqueKeysWithValues: cutClassified.map { ($0.playlistID, $0) })
        XCTAssertEqual(cutByID[12]?.category, .mainFeature)
        XCTAssertNotEqual(cutByID[12]?.category, .playAll)
        XCTAssertNotEqual(cutByID[10]?.category, .episode)
        XCTAssertNotEqual(cutByID[11]?.category, .episode)
    }

    func testDiscInspectorISODetectionAndISOFingerprint() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dvdISO = tmpDir.appendingPathComponent("movie_dvd.iso")
        var dvdBytes = Data(repeating: 0, count: 4096)
        dvdBytes.append(Data("VIDEO_TS".utf8))
        dvdBytes.append(Data(repeating: 0x11, count: 140_000))
        try dvdBytes.write(to: dvdISO)
        XCTAssertEqual(DiscInspector.detectISOMediaType(at: dvdISO), .dvdVideo)

        let fp1 = try XCTUnwrap(DiscBookmarkStore.computeFingerprint(for: dvdISO))
        XCTAssertEqual(fp1.count, 64)
        XCTAssertEqual(DiscBookmarkStore.computeFingerprint(for: dvdISO), fp1)

        // Modifying tail bytes must alter the ISO fingerprint.
        dvdBytes[dvdBytes.count - 1] ^= 0xFF
        try dvdBytes.write(to: dvdISO)
        XCTAssertNotEqual(DiscBookmarkStore.computeFingerprint(for: dvdISO), fp1)

        let bdISO = tmpDir.appendingPathComponent("anime_bd.iso")
        try Data("...BDMV...INDX0300...".utf8).write(to: bdISO)
        XCTAssertEqual(DiscInspector.detectISOMediaType(at: bdISO), .uhdBluRay)
    }

    func testBDMTParserBlocksPathTraversalSymlinkEscapeAndOversizedXML() throws {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let metaDir = tmpRoot.appendingPathComponent("BDMV/META/DL", isDirectory: true)
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let outsideSecret = tmpRoot.appendingPathComponent("secret.jpg")
        try Data("SECRET".utf8).write(to: outsideSecret)
        let safeCover = metaDir.appendingPathComponent("safe.jpg")
        try Data("SAFE".utf8).write(to: safeCover)
        let escapingSymlink = metaDir.appendingPathComponent("escape.jpg")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: outsideSecret)

        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <disclib xmlns="urn:BDA:bdmv;disclib">
          <di:discinfo xmlns:di="urn:BDA:bdmv;discinfo">
            <di:title><di:name>Security Test</di:name></di:title>
            <di:description>
              <di:thumbnail href="../../secret.jpg"/>
              <di:thumbnail href="/etc/passwd"/>
              <di:thumbnail href="escape.jpg"/>
              <di:thumbnail href="safe.jpg"/>
            </di:description>
          </di:discinfo>
        </disclib>
        """
        let parsed = try XCTUnwrap(BDMTParser().parse(data: Data(xml.utf8), languageCode: "jpn", metaDirectory: metaDir))
        XCTAssertEqual(parsed.thumbnails.count, 1)
        XCTAssertEqual(parsed.thumbnails.first?.filename, "safe.jpg")

        // Oversized XML (> maxXMLBytes) must be rejected.
        let oversized = Data(repeating: 0x20, count: BDMTParser.maxXMLBytes + 16)
        XCTAssertNil(BDMTParser().parse(data: oversized, languageCode: "jpn", metaDirectory: metaDir))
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
