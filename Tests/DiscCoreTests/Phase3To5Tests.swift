import DiscCore
import DiscTools
import Foundation
import PlayerEngine
import XCTest

final class Phase3To5Tests: XCTestCase {
    // MARK: - Phase 3: HDR Transfer, Subtitle Peak & Menu Commands

    func testHDRTransferModeParsingAndColorspaceHint() {
        XCTAssertEqual(HDRTransferMode.fromMPVGamma("pq"), .pq)
        XCTAssertEqual(HDRTransferMode.fromMPVGamma("smpte2084"), .pq)
        XCTAssertEqual(HDRTransferMode.fromMPVGamma("hlg"), .hlg)
        XCTAssertEqual(HDRTransferMode.fromMPVGamma("bt.1886"), .sdr)
        XCTAssertEqual(HDRTransferMode.fromMPVGamma(nil), .sdr)

        XCTAssertTrue(HDRTransferMode.pq.isHDR)
        XCTAssertTrue(HDRTransferMode.hlg.isHDR)
        XCTAssertFalse(HDRTransferMode.sdr.isHDR)

        // SDR OpenGL vo=libmpv (supportsNativeMetalEDR == false) must never enable target-colorspace-hint.
        XCTAssertFalse(
            MPVPlaybackConfigBuilder.shouldEnableTargetColorspaceHint(
                isHDRTransfer: true,
                supportsNativeMetalEDR: false
            )
        )
        XCTAssertTrue(
            MPVPlaybackConfigBuilder.shouldEnableTargetColorspaceHint(
                isHDRTransfer: true,
                supportsNativeMetalEDR: true
            )
        )
        XCTAssertFalse(
            MPVPlaybackConfigBuilder.shouldEnableTargetColorspaceHint(
                isHDRTransfer: false,
                supportsNativeMetalEDR: true
            )
        )

        XCTAssertEqual(MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(120), 120)
        XCTAssertEqual(MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(2), 10)
        XCTAssertEqual(MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(2500), 1000)

        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .select), ["discnav", "select"])
        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .popup), ["discnav", "popup"])
        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .mouseMove), ["discnav", "mouse-move"])
        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .mouseClick), ["discnav", "mouse-click"])
        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .mouse), ["discnav", "mouse-click"])
    }

    func testProgressiveZeroCopyHWDecDVDTargetRegionAndEndFileBookmarkPolicy() {
        // 4K progressive playback in .auto mode must stay on zero-copy videotoolbox.
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.resolvedHardwareDecoder(isInterlaced: false, deinterlaceMode: .auto),
            "videotoolbox"
        )
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.resolvedHardwareDecoder(isInterlaced: true, deinterlaceMode: .auto),
            "videotoolbox-copy"
        )
        XCTAssertEqual(
            MPVPlaybackConfigBuilder.resolvedHardwareDecoder(isInterlaced: false, deinterlaceMode: .bob60p),
            "videotoolbox-copy"
        )

        // DVD title targeting and Blu-ray region mapping.
        XCTAssertEqual(MPVPlaybackConfigBuilder.dvdTarget(), "dvd://")
        XCTAssertEqual(MPVPlaybackConfigBuilder.dvdTarget(titleID: nil), "dvd://")
        XCTAssertEqual(MPVPlaybackConfigBuilder.dvdTarget(titleID: 0), "dvd://")
        XCTAssertEqual(MPVPlaybackConfigBuilder.dvdTarget(titleID: 3), "dvd://3")

        XCTAssertEqual(MPVPlaybackConfigBuilder.bluRayRegionOptionValue(for: .regionA), "a")
        XCTAssertEqual(MPVPlaybackConfigBuilder.bluRayRegionOptionValue(for: .regionB), "b")
        XCTAssertEqual(MPVPlaybackConfigBuilder.bluRayRegionOptionValue(for: .regionC), "c")

        // Resume bookmark must survive STOP/REDIRECT emitted by `loadfile ... replace`,
        // and only clear on ERROR or natural EOF.
        XCTAssertFalse(MPVPlaybackConfigBuilder.shouldClearPendingResume(for: .stop))
        XCTAssertFalse(MPVPlaybackConfigBuilder.shouldClearPendingResume(for: .redirect))
        XCTAssertFalse(MPVPlaybackConfigBuilder.shouldClearPendingResume(for: .quit))
        XCTAssertTrue(MPVPlaybackConfigBuilder.shouldClearPendingResume(for: .error))
        XCTAssertTrue(MPVPlaybackConfigBuilder.shouldClearPendingResume(for: .eof))
    }

    @MainActor
    func testMPVEngineDeinitAndShutdownInvokeRenderDetachAndResetState() throws {
        var deinitDetachCount = 0
        try autoreleasepool {
            let engine = MPVEngine()
            engine.bluRayRegion = .regionB
            try engine.initializeIfNeeded()
            engine.onBeforeShutdown = {
                deinitDetachCount += 1
            }
            // Drop without explicit shutdown(): deinit must invoke render-context detach BEFORE mpv_terminate_destroy.
        }
        XCTAssertEqual(deinitDetachCount, 1, "MPVEngine.deinit must invoke onBeforeShutdown before destroying mpv_handle")

        var shutdownDetachCount = 0
        let engine = MPVEngine()
        try engine.initializeIfNeeded()
        engine.onBeforeShutdown = {
            shutdownDetachCount += 1
        }
        let bookmark = DiscBookmark(discID: "dvd-test", playlistID: 2, positionSeconds: 42.0)
        engine.setPendingResume(bookmark)
        try engine.loadDVD(discPath: "/nonexistent/dvd", titleID: 2)
        XCTAssertEqual(engine.pendingResumeBookmark, bookmark, "loadDVD must preserve queued resume bookmark")

        engine.shutdown()
        XCTAssertEqual(shutdownDetachCount, 1)
        XCTAssertFalse(engine.isReady)
        XCTAssertFalse(engine.isActive)
        XCTAssertFalse(engine.isLoading)
        XCTAssertNil(engine.rawHandle)
        XCTAssertNil(engine.pendingResumeBookmark)
        XCTAssertEqual(engine.hdrTransferMode, .sdr)
        XCTAssertEqual(engine.videoResolution, "")
        XCTAssertEqual(engine.currentChapterIndex, -1)
    }

    // MARK: - Phase 4: BD-J Environment Bridge (.jar discovery)

    func testBDJEnvironmentBridgeJarDiscovery() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // Missing JARs -> incomplete
        let emptyBridge = BDJEnvironmentBridge(searchDirectories: [tmpDir.path])
        XCTAssertFalse(emptyBridge.discoverJars().isComplete)
        XCTAssertEqual(emptyBridge.evaluateJarReadiness().severity, .info)

        // Only j2se JAR (missing awt JAR) -> still incomplete
        try Data().write(to: tmpDir.appendingPathComponent("libbluray-j2se-1.4.0.jar"))
        XCTAssertFalse(emptyBridge.discoverJars().isComplete)

        // Both required JARs present in the same dir -> complete & single-path LIBBLURAY_CP (j2se JAR)
        try Data().write(to: tmpDir.appendingPathComponent("libbluray-awt-j2se-1.4.0.jar"))
        let status = emptyBridge.discoverJars()
        XCTAssertTrue(status.isComplete)
        XCTAssertEqual(status.j2seJarPath, "\(tmpDir.path)/libbluray-j2se-1.4.0.jar")
        XCTAssertEqual(status.awtJarPath, "\(tmpDir.path)/libbluray-awt-j2se-1.4.0.jar")
        XCTAssertEqual(status.classpath, "\(tmpDir.path)/libbluray-j2se-1.4.0.jar")
        XCTAssertFalse(status.classpath?.contains(":") ?? true)
        XCTAssertEqual(emptyBridge.evaluateJarReadiness().severity, .ok)
    }

    // MARK: - Phase 5: Ripping, Progress Parsers, iPad MP4 Preset & Folder Sanitization

    func testMakeMKVProgressParserAndBuilders() {
        let parsed = MakeMKVProgressParser.parseProgress(line: "PRGV:32768,16384,65536")
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.current ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(parsed?.total ?? 0, 0.25, accuracy: 0.001)
        XCTAssertNil(MakeMKVProgressParser.parseProgress(line: "MSG:1005,0,1,\"Started\""))

        // MakeMKV Beta Key expiry detection must match MSG:5050 / evaluation text, NEVER ffmpeg frame/size 5050.
        XCTAssertTrue(MakeMKVProgressParser.isBetaKeyExpired(line: "MSG:5050,0,0,\"Evaluation period has expired\""))
        XCTAssertTrue(MakeMKVProgressParser.isBetaKeyExpired(line: "MSG:5051,0,0,\"Shareware functionality has expired\""))
        XCTAssertTrue(MakeMKVProgressParser.isBetaKeyExpired(line: "This application version is too old; evaluation period has expired."))
        XCTAssertFalse(MakeMKVProgressParser.isBetaKeyExpired(line: "frame=5050"))
        XCTAssertFalse(MakeMKVProgressParser.isBetaKeyExpired(line: "total_size=5050123"))
        XCTAssertFalse(MakeMKVProgressParser.isBetaKeyExpired(line: "out_time_us=5050000"))
        XCTAssertFalse(MakeMKVProgressParser.isBetaKeyExpired(line: "05050.mpls"))

        // mkvmerge progress parser.
        XCTAssertEqual(MKVMergeProgressParser.parseProgress(line: "Progress: 0%") ?? -1, 0.0, accuracy: 0.0001)
        XCTAssertEqual(MKVMergeProgressParser.parseProgress(line: "Progress: 42%") ?? -1, 0.42, accuracy: 0.0001)
        XCTAssertEqual(MKVMergeProgressParser.parseProgress(line: "Progress: 100%") ?? -1, 1.0, accuracy: 0.0001)
        XCTAssertNil(MKVMergeProgressParser.parseProgress(line: "Multiplexing took 4 seconds."))

        // ffmpeg -progress pipe:1 parser and log-buffer key=value filter.
        XCTAssertTrue(FFmpegProgressParser.isProgressKeyValueLine("frame=5050"))
        XCTAssertTrue(FFmpegProgressParser.isProgressKeyValueLine("out_time_us=60000000"))
        XCTAssertTrue(FFmpegProgressParser.isProgressKeyValueLine("speed=2.45x"))
        XCTAssertTrue(FFmpegProgressParser.isProgressKeyValueLine("progress=continue"))
        XCTAssertTrue(FFmpegProgressParser.isProgressKeyValueLine("stream_0_0_q=28.0"))
        XCTAssertFalse(FFmpegProgressParser.isProgressKeyValueLine("  Duration: 01:42:15.30, start: 0.000000"))
        XCTAssertFalse(FFmpegProgressParser.isProgressKeyValueLine("Error while opening encoder"))

        let bannerDuration = FFmpegProgressParser.parseBannerDurationSeconds(
            line: "  Duration: 01:42:15.30, start: 0.000000, bitrate: 32000 kb/s"
        )
        XCTAssertEqual(bannerDuration ?? 0, 6135.3, accuracy: 0.01)
        XCTAssertEqual(FFmpegProgressParser.parseOutTimeSeconds(line: "out_time_us=30000000") ?? 0, 30.0, accuracy: 0.001)
        XCTAssertEqual(FFmpegProgressParser.parseOutTimeSeconds(line: "out_time=00:01:30.500000") ?? 0, 90.5, accuracy: 0.001)
        XCTAssertEqual(
            FFmpegProgressParser.parseProgress(line: "out_time_us=60000000", totalDurationSeconds: 120.0) ?? 0,
            0.5,
            accuracy: 0.001
        )
        XCTAssertEqual(
            FFmpegProgressParser.parseProgress(line: "progress=end", totalDurationSeconds: 120.0) ?? 0,
            1.0,
            accuracy: 0.001
        )

        // Backup folderName sanitization against path traversal.
        XCTAssertEqual(MakeMKVCommandBuilder.sanitizeBackupFolderName("../../etc/passwd"), "etc_passwd")
        XCTAssertEqual(MakeMKVCommandBuilder.sanitizeBackupFolderName("../MY_ANIME_VOL1"), "MY_ANIME_VOL1")
        XCTAssertEqual(MakeMKVCommandBuilder.sanitizeBackupFolderName("a/b\\c:d"), "a_b_c_d")
        XCTAssertEqual(MakeMKVCommandBuilder.sanitizeBackupFolderName(".hidden"), "hidden")
        XCTAssertFalse(MakeMKVCommandBuilder.sanitizeBackupFolderName("...hidden").contains(".."))
        XCTAssertFalse(MakeMKVCommandBuilder.sanitizeBackupFolderName("...hidden").hasPrefix("."))
        XCTAssertEqual(MakeMKVCommandBuilder.sanitizeBackupFolderName("../../..", fallback: "SAFE_BACKUP"), "SAFE_BACKUP")
        XCTAssertFalse(MakeMKVCommandBuilder.sanitizeBackupFolderName("../foo/..").contains(".."))
        XCTAssertFalse(MakeMKVCommandBuilder.sanitizeBackupFolderName("../foo/bar").contains("/"))

        let mkvArgs = MKVMergeCommandBuilder.remuxArguments(
            inputPath: "/tmp/BDMV/PLAYLIST/00001.mpls",
            outputMKVPath: "/tmp/ep01.mkv",
            audioTrackIDs: [1, 2],
            subtitleTrackIDs: [3]
        )
        XCTAssertEqual(mkvArgs, ["-o", "/tmp/ep01.mkv", "--audio-tracks", "1,2", "--subtitle-tracks", "3", "/tmp/BDMV/PLAYLIST/00001.mpls"])

        // Archive HEVC MKV preset preserves all tracks and subtitles.
        XCTAssertEqual(VideoToolboxTranscodePreset.archiveHEVC.defaultFileExtension, "mkv")
        XCTAssertEqual(VideoToolboxTranscodePreset.compatH264.defaultFileExtension, "mkv")
        let vtArgs = VideoToolboxTranscodeBuilder.transcodeArguments(
            inputPath: "/tmp/ep01.mkv",
            outputPath: "/tmp/ep01_hevc.mkv",
            preset: .archiveHEVC
        )
        XCTAssertTrue(vtArgs.contains("hevc_videotoolbox"))
        XCTAssertTrue(vtArgs.contains("hvc1"))
        XCTAssertTrue(vtArgs.contains("-c:a"))
        XCTAssertTrue(vtArgs.contains("-c:s"))

        // iPad HEVC preset defaults to .mp4, transcodes audio to AAC 256k, drops PGS (-sn), and adds +faststart.
        XCTAssertEqual(VideoToolboxTranscodePreset.ipadHEVC.defaultFileExtension, "mp4")
        let ipadArgs = VideoToolboxTranscodeBuilder.transcodeArguments(
            inputPath: "/tmp/ep01.mkv",
            outputPath: "/tmp/ep01_ipad.mp4",
            preset: .ipadHEVC
        )
        XCTAssertEqual(
            ipadArgs,
            [
                "-y",
                "-i", "/tmp/ep01.mkv",
                "-map", "0:v:0",
                "-map", "0:a?",
                "-sn",
                "-c:v", "hevc_videotoolbox",
                "-q:v", "58",
                "-tag:v", "hvc1",
                "-c:a", "aac",
                "-b:a", "256k",
                "-movflags", "+faststart",
                "-progress", "pipe:1",
                "/tmp/ep01_ipad.mp4"
            ]
        )
    }

    // MARK: - Phase 5: Burning, drutil Selectors & XML Parser

    func testDRUtilCommandBuilderAndXMLParser() throws {
        // Without selector.
        XCTAssertEqual(
            DRUtilCommandBuilder.burnArguments(imagePath: "/tmp/bd.cdr", speed: 4, verify: true),
            ["burn", "-verify", "-speed", "4", "/tmp/bd.cdr"]
        )
        XCTAssertEqual(DRUtilCommandBuilder.eraseArguments(mode: .quick), ["erase", "quick"])
        XCTAssertEqual(DRUtilCommandBuilder.eraseArguments(mode: .full), ["erase", "full"])
        XCTAssertEqual(DRUtilCommandBuilder.statusXMLArguments(), ["status", "-xml"])

        // With selector: -drive <sel> MUST precede verb (`burn`, `erase`, `status`).
        XCTAssertEqual(
            DRUtilCommandBuilder.burnArguments(
                imagePath: "/tmp/bd.dmg",
                speed: 2,
                verify: false,
                driveSelector: "PIONEER BD-RW BDR-XD08U"
            ),
            ["-drive", "PIONEER BD-RW BDR-XD08U", "burn", "-noverify", "-speed", "2", "/tmp/bd.dmg"]
        )
        XCTAssertEqual(
            DRUtilCommandBuilder.eraseArguments(mode: .full, driveSelector: "2"),
            ["-drive", "2", "erase", "full"]
        )
        XCTAssertEqual(
            DRUtilCommandBuilder.statusXMLArguments(driveSelector: "PIONEER BD-RW BDR-XD08U"),
            ["-drive", "PIONEER BD-RW BDR-XD08U", "status", "-xml"]
        )

        // BSD device name detection and deterministic valid selector generation (never BSD "diskN").
        XCTAssertTrue(DRUtilCommandBuilder.isBSDDeviceName("disk4"))
        XCTAssertTrue(DRUtilCommandBuilder.isBSDDeviceName("disk4s1"))
        XCTAssertTrue(DRUtilCommandBuilder.isBSDDeviceName("/dev/rdisk12"))
        XCTAssertFalse(DRUtilCommandBuilder.isBSDDeviceName("PIONEER BD-RW BDR-XD08U"))
        XCTAssertFalse(DRUtilCommandBuilder.isBSDDeviceName("1"))

        let pioneer1 = OpticalDrive(id: "disk4", bsdName: "disk4", vendor: "PIONEER", model: "BD-RW BDR-XD08U")
        let pioneer2 = OpticalDrive(id: "disk5", bsdName: "disk5", vendor: "PIONEER", model: "BD-RW BDR-XD08U")
        let unnamedDrive = OpticalDrive(id: "disk6", bsdName: "disk6", vendor: "", model: "disk6")

        XCTAssertEqual(
            DRUtilCommandBuilder.driveSelector(for: pioneer1, in: [pioneer1]),
            "PIONEER BD-RW BDR-XD08U"
        )
        // Duplicate identical hardware models fall back to 1-based drive indices.
        XCTAssertEqual(
            DRUtilCommandBuilder.driveSelector(for: pioneer1, in: [pioneer1, pioneer2]),
            "1"
        )
        XCTAssertEqual(
            DRUtilCommandBuilder.driveSelector(for: pioneer2, in: [pioneer1, pioneer2]),
            "2"
        )
        // Drive whose model is a BSD name falls back to 1-based index (never "disk6").
        let unnamedSelector = DRUtilCommandBuilder.driveSelector(for: unnamedDrive, in: [pioneer1, unnamedDrive])
        XCTAssertEqual(unnamedSelector, "2")
        XCTAssertFalse(DRUtilCommandBuilder.isBSDDeviceName(unnamedSelector ?? ""))
        XCTAssertNil(DRUtilCommandBuilder.driveSelector(for: unnamedDrive, in: []))

        // Real macOS drutil status -xml key: DRDeviceMediaSpaceFreeKey.
        let realKeyPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>vendor</key>
            <string>PIONEER</string>
            <key>product</key>
            <string>BD-RW BDR-XD08U</string>
            <key>status</key>
            <dict>
                <key>DRDeviceMediaInfoKey</key>
                <dict>
                    <key>DRDeviceMediaTypeKey</key>
                    <string>DRDeviceMediaTypeBDRE</string>
                    <key>DRDeviceMediaIsBlankKey</key>
                    <true/>
                    <key>DRDeviceMediaIsErasableKey</key>
                    <true/>
                    <key>DRDeviceMediaSpaceFreeKey</key>
                    <integer>12219392</integer>
                </dict>
            </dict>
        </dict>
        </plist>
        """

        let parsedReal = try XCTUnwrap(DRUtilXMLParser.parseStatus(plistData: Data(realKeyPlist.utf8)))
        XCTAssertEqual(parsedReal.driveName, "PIONEER BD-RW BDR-XD08U")
        XCTAssertEqual(parsedReal.mediaType, "DRDeviceMediaTypeBDRE")
        XCTAssertTrue(parsedReal.isBlank)
        XCTAssertTrue(parsedReal.isErasable)
        XCTAssertEqual(parsedReal.freeSpaceMB, 12219392 / 512)

        // Fallback key: DRDeviceMediaFreeSpaceKey.
        let fallbackKeyPlist = realKeyPlist.replacingOccurrences(
            of: "DRDeviceMediaSpaceFreeKey",
            with: "DRDeviceMediaFreeSpaceKey"
        )
        let parsedFallback = try XCTUnwrap(DRUtilXMLParser.parseStatus(plistData: Data(fallbackKeyPlist.utf8)))
        XCTAssertEqual(parsedFallback.freeSpaceMB, 12219392 / 512)
        XCTAssertNil(DRUtilXMLParser.parseStatus(plistData: Data("not-a-plist".utf8)))
    }
}
