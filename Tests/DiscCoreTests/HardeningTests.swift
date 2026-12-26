import DiscCore
import DiscTools
import Foundation
import PlayerEngine
import XCTest

/// Behavioral and concurrency hardening tests verifying real subprocess pipe draining,
/// EOF line-buffering, DiskArbitration slice deduplication, recursive UDF metadata stripping,
/// MakeMKV multi-drive isolation, MPVEngine retain-cycle elimination, and drive lease enforcement.
final class HardeningTests: XCTestCase {
    // MARK: - ProcessRunner (Pipe Deadlock, Watchdog Timeout, Chunked Streaming)

    func testProcessRunnerLargeOutputDoesNotDeadlockPipe() async {
        // Emit ~264 KB (>4x macOS 64 KB pipe buffer) to verify concurrent pipe draining.
        let result = await ProcessRunner.runCapture(
            executable: "/bin/sh",
            arguments: ["-c", "yes '0123456789abcdef0123456789abcdef' | head -n 8000"],
            timeoutSeconds: 10.0
        )
        XCTAssertNil(result.launchError)
        XCTAssertFalse(result.timedOut, "Large output must not deadlock on pipe buffer")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertGreaterThan(result.outputData.count, 200_000)
    }

    func testProcessRunnerWatchdogTerminatesHungProcess() async {
        let start = Date()
        let result = await ProcessRunner.runCapture(
            executable: "/bin/sleep",
            arguments: ["10"],
            timeoutSeconds: 0.3
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(elapsed, 4.0, "Watchdog must promptly terminate hung subprocess")
    }

    func testProcessRunnerStreamingReassemblesSplitLinesAndCleanlyHandlesEOF() async {
        let collector = ThreadSafeLineCollector()
        let script = """
        printf 'PRGV:16384,'
        sleep 0.05
        printf '32768,65536\\n'
        printf '日本語テスト\\r\\n'
        printf 'TRAILING_NO_NEWLINE'
        """
        let result = await ProcessRunner.runStreaming(
            executable: "/bin/sh",
            arguments: ["-c", script]
        ) { line in
            collector.append(line)
        }

        XCTAssertNil(result.launchError)
        XCTAssertEqual(result.exitCode, 0)
        let lines = collector.snapshot()
        XCTAssertEqual(lines, [
            "PRGV:16384,32768,65536",
            "日本語テスト",
            "TRAILING_NO_NEWLINE"
        ])
        let parsed = MakeMKVProgressParser.parseProgress(line: lines[0])
        XCTAssertEqual(parsed?.current ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(parsed?.total ?? 0, 0.5, accuracy: 0.001)
    }

    // MARK: - OpticalDriveMonitor Whole-Disk & Slice Deduplication

    func testOpticalDriveMonitorDeduplicatesWholeDiskAndPartitionSlice() {
        XCTAssertEqual(OpticalDriveMonitor.wholeDiskBSDName(from: "disk4"), "disk4")
        XCTAssertEqual(OpticalDriveMonitor.wholeDiskBSDName(from: "disk4s1"), "disk4")
        XCTAssertEqual(OpticalDriveMonitor.wholeDiskBSDName(from: "/dev/rdisk12s2"), "disk12")
        XCTAssertEqual(OpticalDriveMonitor.wholeDiskBSDName(from: "/dev/disk7"), "disk7")

        var table: [String: OpticalDrive] = [:]

        // 1. Whole-disk appears first (unmounted -> blankDisc).
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "disk4",
                isRemoval: false,
                mediaKind: "IOBDMedia",
                vendor: "PIONEER",
                model: "BD-RW BDR-XD08U",
                preclassifiedMediaType: .blankDisc
            ),
            to: &table
        )
        XCTAssertEqual(table.count, 1)
        XCTAssertEqual(table["disk4"]?.mediaType, .blankDisc)

        // 2. Partition slice mounts -> enriches disk4 instead of adding duplicate disk4s1 row.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "disk4s1",
                isRemoval: false,
                mediaKind: "IOBDMedia",
                mountPath: "/Volumes/JP_ANIME_BD",
                volumeName: "JP_ANIME_BD",
                preclassifiedMediaType: .bluRay
            ),
            to: &table
        )
        XCTAssertEqual(table.count, 1, "Whole disk and slice must merge into a single drive entry")
        XCTAssertEqual(table["disk4"]?.mountPath, "/Volumes/JP_ANIME_BD")
        XCTAssertEqual(table["disk4"]?.mediaType, .bluRay)
        XCTAssertEqual(table["disk4"]?.vendor, "PIONEER")

        // 3. Subsequent whole-disk refresh must NOT clobber mounted slice metadata.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(
                bsdName: "disk4",
                isRemoval: false,
                mediaKind: "IOBDMedia",
                vendor: "PIONEER",
                model: "BD-RW BDR-XD08U",
                preclassifiedMediaType: .blankDisc
            ),
            to: &table
        )
        XCTAssertEqual(table.count, 1)
        XCTAssertEqual(table["disk4"]?.mountPath, "/Volumes/JP_ANIME_BD")
        XCTAssertEqual(table["disk4"]?.mediaType, .bluRay)

        // 4. Slice unmounts -> clears mountPath while keeping physical drive entry.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(bsdName: "disk4s1", isRemoval: true),
            to: &table
        )
        XCTAssertEqual(table.count, 1)
        XCTAssertNil(table["disk4"]?.mountPath)
        XCTAssertEqual(table["disk4"]?.mediaType, .blankDisc)

        // 5. Whole-disk disappears -> removes entry completely.
        OpticalDriveMonitor.applyEvent(
            OpticalDiskEventPayload(bsdName: "disk4", isRemoval: true),
            to: &table
        )
        XCTAssertTrue(table.isEmpty)
    }

    // MARK: - MakeMKV Multi-Drive Isolation

    func testMakeMKVRobotParserDoesNotSmearLibreDriveAcrossMultipleDrives() {
        let output = """
        MSG:1005,0,1,"MakeMKV v1.18.1 darwin(arm64-release) started","%1 started","MakeMKV v1.18.1 darwin(arm64-release)"
        MSG:1004,0,1,"LibreDrive Information - Status: Enabled","LibreDrive Information - Status: Enabled"
        MSG:1004,0,1,"Drive platform: RS8B11","Drive platform: RS8B11"
        DRV:0,2,999,1,"BD-RE PIONEER BD-RW BDR-XD08U 1.01","DISC_A","/dev/rdisk4"
        DRV:1,2,999,1,"BD-RE MATSHITA BD-MLT UJ272 1.00","","/dev/rdisk5"
        """

        let report = MakeMKVRobotParser.parse(output: output)
        XCTAssertEqual(report.drives.count, 2)
        XCTAssertEqual(report.drives[0].libreDriveStatus, .unknown)
        XCTAssertNil(report.drives[0].drivePlatform)
        XCTAssertEqual(report.drives[1].libreDriveStatus, .disabled, "Matshita must never inherit Pioneer's LibreDrive Enabled status")
        XCTAssertTrue(report.drives[1].isStrictRPC2Mechanism)
    }

    // MARK: - UDF 2.50 Mastering Specs, Recursive Metadata Strip & Explicit -drive Targeting

    func testUDFMasteringRecursiveMetadataStripAndWritableImageArgs() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let streamDir = tmp.appendingPathComponent("BDMV/STREAM", isDirectory: true)
        let spotlightDir = tmp.appendingPathComponent(".Spotlight-V100", isDirectory: true)
        try FileManager.default.createDirectory(at: streamDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spotlightDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let realIndex = tmp.appendingPathComponent("BDMV/index.bdmv")
        let nestedDS = streamDir.appendingPathComponent(".DS_Store")
        let appleDouble = streamDir.appendingPathComponent("._00001.m2ts")
        let spotlightDB = spotlightDir.appendingPathComponent("store.db")

        try Data("INDX0200".utf8).write(to: realIndex)
        try Data([0, 1]).write(to: nestedDS)
        try Data([0, 2]).write(to: appleDouble)
        try Data([0, 3]).write(to: spotlightDB)

        let removed = UDFMasteringSpec.stripMetadataArtifacts(in: tmp)
        XCTAssertGreaterThanOrEqual(removed, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: realIndex.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: nestedDS.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: appleDouble.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: spotlightDir.path))

        let createArgs = UDFMasteringSpec.bluRayWritableImageCreateArguments(sizeMB: 256, outputImagePath: "/tmp/bd_udf250")
        XCTAssertTrue(createArgs.contains("UDRW"), "Must create writable UDRW image rather than read-only UDTO")
        XCTAssertFalse(createArgs.contains("UDTO"))

        let tinyCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: tmp, requiredBytes: 1024 * 1024)
        XCTAssertTrue(tinyCheck.sufficient)
        let impossibleCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: tmp, requiredBytes: UInt64.max / 2)
        XCTAssertFalse(impossibleCheck.sufficient)

        XCTAssertEqual(
            DRUtilCommandBuilder.burnArguments(imagePath: "/tmp/bd.dmg", speed: 2, verify: true, driveSelector: "disk4"),
            ["burn", "-drive", "disk4", "-verify", "-speed", "2", "/tmp/bd.dmg"]
        )
        XCTAssertEqual(
            DRUtilCommandBuilder.eraseArguments(mode: .quick, driveSelector: "disk4"),
            ["erase", "-drive", "disk4", "quick"]
        )
    }

    // MARK: - MPVEngine No Retain Cycle & Deterministic Pending Resume

    @MainActor
    func testMPVEngineHasNoRetainCycleAndClearsPendingResume() throws {
        weak var weakEngine: MPVEngine?

        try autoreleasepool {
            let engine = MPVEngine()
            weakEngine = engine
            try engine.initializeIfNeeded()
            XCTAssertTrue(engine.isReady)
            XCTAssertFalse(engine.supportsNativeMetalEDR)

            let bookmark = DiscBookmark(
                discID: "test-disc",
                playlistID: 1,
                positionSeconds: 120.5,
                audioTrackID: 2,
                subtitleTrackID: 1,
                subtitleDelaySeconds: -0.1
            )
            engine.setPendingResume(bookmark)
            XCTAssertEqual(engine.pendingResumeBookmark, bookmark)

            engine.stop()
            XCTAssertNil(engine.pendingResumeBookmark)
            // Deliberately drop engine WITHOUT calling shutdown() to prove deinit is reachable (no retain cycle).
        }

        XCTAssertNil(weakEngine, "MPVEngine must not retain itself through mpv_set_wakeup_callback")
    }

    // MARK: - BurnJobManager Lease Exclusivity

    @MainActor
    func testBurnJobManagerRespectsBusyDriveLeaseAndDoesNotMutateRunningState() async throws {
        let coordinator = DriveSessionCoordinator()
        let ripLease = try await coordinator.acquire(driveID: "disk4", role: .ripping)

        let burnManager = BurnJobManager()
        await burnManager.runErase(
            mode: .quick,
            driveID: "disk4",
            coordinator: coordinator,
            driveSelector: "disk4"
        )

        XCTAssertFalse(burnManager.isRunning)
        XCTAssertNotNil(burnManager.lastError)
        let active = await coordinator.currentLease(for: "disk4")
        XCTAssertEqual(active?.id, ripLease.id, "Failed burn acquisition must leave existing ripping lease intact")
        await coordinator.release(ripLease)
    }
}

private final class ThreadSafeLineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
