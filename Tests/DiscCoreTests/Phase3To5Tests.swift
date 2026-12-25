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

        XCTAssertEqual(MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(120), 120)
        XCTAssertEqual(MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(2), 10)
        XCTAssertEqual(MPVPlaybackConfigBuilder.clampedSubtitleHDRPeak(2500), 1000)

        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .select), ["discnav", "select"])
        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .popup), ["discnav", "popup"])
        XCTAssertEqual(MPVPlaybackConfigBuilder.discNavCommand(for: .mouseMove), ["discnav", "mouse_move"])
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

        // Both required JARs present -> complete & valid classpath
        try Data().write(to: tmpDir.appendingPathComponent("libbluray-awt-j2se-1.4.0.jar"))
        let status = emptyBridge.discoverJars()
        XCTAssertTrue(status.isComplete)
        XCTAssertEqual(status.classpath, "\(tmpDir.path)/libbluray-j2se-1.4.0.jar:\(tmpDir.path)/libbluray-awt-j2se-1.4.0.jar")
        XCTAssertEqual(emptyBridge.evaluateJarReadiness().severity, .ok)
    }

    // MARK: - Phase 5: Ripping & VideoToolbox Transcoding Builders

    func testMakeMKVProgressParserAndBuilders() {
        let parsed = MakeMKVProgressParser.parseProgress(line: "PRGV:32768,16384,65536")
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.current ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(parsed?.total ?? 0, 0.25, accuracy: 0.001)
        XCTAssertNil(MakeMKVProgressParser.parseProgress(line: "MSG:1005,0,1,\"Started\""))

        let mkvArgs = MKVMergeCommandBuilder.remuxArguments(
            inputPath: "/tmp/BDMV/PLAYLIST/00001.mpls",
            outputMKVPath: "/tmp/ep01.mkv",
            audioTrackIDs: [1, 2],
            subtitleTrackIDs: [3]
        )
        XCTAssertEqual(mkvArgs, ["-o", "/tmp/ep01.mkv", "--audio-tracks", "1,2", "--subtitle-tracks", "3", "/tmp/BDMV/PLAYLIST/00001.mpls"])

        let vtArgs = VideoToolboxTranscodeBuilder.transcodeArguments(
            inputPath: "/tmp/ep01.mkv",
            outputPath: "/tmp/ep01_hevc.mkv",
            preset: .archiveHEVC
        )
        XCTAssertTrue(vtArgs.contains("hevc_videotoolbox"))
        XCTAssertTrue(vtArgs.contains("hvc1"))
        XCTAssertTrue(vtArgs.contains("-c:a"))
        XCTAssertTrue(vtArgs.contains("-c:s"))
    }

    // MARK: - Phase 5: Burning & drutil XML Parser

    func testDRUtilCommandBuilderAndXMLParser() throws {
        XCTAssertEqual(
            DRUtilCommandBuilder.burnArguments(imagePath: "/tmp/bd.cdr", speed: 4, verify: true),
            ["burn", "-verify", "-speed", "4", "/tmp/bd.cdr"]
        )
        XCTAssertEqual(DRUtilCommandBuilder.eraseArguments(mode: .quick), ["erase", "quick"])
        XCTAssertEqual(DRUtilCommandBuilder.eraseArguments(mode: .full), ["erase", "full"])

        let samplePlist = """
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
                    <key>DRDeviceMediaFreeSpaceKey</key>
                    <integer>12219392</integer>
                </dict>
            </dict>
        </dict>
        </plist>
        """

        let parsed = try XCTUnwrap(DRUtilXMLParser.parseStatus(plistData: Data(samplePlist.utf8)))
        XCTAssertEqual(parsed.driveName, "PIONEER BD-RW BDR-XD08U")
        XCTAssertEqual(parsed.mediaType, "DRDeviceMediaTypeBDRE")
        XCTAssertTrue(parsed.isBlank)
        XCTAssertTrue(parsed.isErasable)
        XCTAssertEqual(parsed.freeSpaceMB, 12219392 / 512)
    }
}
