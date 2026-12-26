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

    func testProcessRunnerMergeStderrFalseSeparatesStdoutAndStderr() async {
        let result = await ProcessRunner.runCapture(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'STDOUT_PAYLOAD\\n'; printf 'STDERR_NOISE\\n' >&2"],
            timeoutSeconds: 5.0,
            mergeStderr: false
        )
        XCTAssertNil(result.launchError)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.outputString, "STDOUT_PAYLOAD\n")
        XCTAssertEqual(result.stderrString, "STDERR_NOISE\n")
    }

    func testProcessRunnerStreamingLargeOutputAndCancellation() async {
        // 1. Stream >64 KB (~123 KB across 3000 lines) to confirm zero pipe deadlock.
        let largeCollector = ThreadSafeLineCollector()
        let largeResult = await ProcessRunner.runStreaming(
            executable: "/bin/sh",
            arguments: ["-c", "yes '0123456789abcdef0123456789abcdef01234567' | head -n 3000"],
            timeoutSeconds: 10.0
        ) { line in
            largeCollector.append(line)
        }
        XCTAssertNil(largeResult.launchError)
        XCTAssertFalse(largeResult.timedOut)
        XCTAssertEqual(largeResult.exitCode, 0)
        let streamedLines = largeCollector.snapshot()
        XCTAssertEqual(streamedLines.count, 3000)
        XCTAssertEqual(streamedLines.first, "0123456789abcdef0123456789abcdef01234567")

        // 2. Cancel a long-running streaming subprocess promptly via ProcessCancellationHandle.
        let cancelHandle = ProcessCancellationHandle()
        let seenCollector = ThreadSafeLineCollector()
        let start = Date()
        let cancelResult = await ProcessRunner.runStreaming(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'READY\\n'; exec /bin/sleep 30"],
            timeoutSeconds: 10.0,
            cancellation: cancelHandle
        ) { line in
            seenCollector.append(line)
            if line == "READY" {
                cancelHandle.cancel()
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNil(cancelResult.launchError)
        XCTAssertTrue(cancelHandle.isCancelled)
        XCTAssertNotEqual(cancelResult.exitCode, 0)
        XCTAssertLessThan(elapsed, 4.0, "Cancelling a streaming subprocess must terminate promptly")
        XCTAssertTrue(seenCollector.snapshot().contains("READY"))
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
        XCTAssertEqual(
            createArgs,
            ["create", "-size", "256m", "-layout", "NONE", "-type", "UDIF", "-ov", "-o", "/tmp/bd_udf250"]
        )
        XCTAssertFalse(createArgs.contains("-fs"), "hdiutil create must omit invalid -fs NONE flag")
        XCTAssertFalse(createArgs.contains("UDRW"))
        XCTAssertFalse(createArgs.contains("UDTO"))

        XCTAssertEqual(
            UDFMasteringSpec.bluRayMountArguments(imagePath: "/tmp/bd_udf250.dmg", mountPoint: "/tmp/udf_mount"),
            ["attach", "-readwrite", "-nobrowse", "-mountpoint", "/tmp/udf_mount", "/tmp/bd_udf250.dmg"]
        )
        XCTAssertEqual(
            UDFMasteringSpec.parseAttachedDeviceNode(from: "hdiutil notice\n/dev/disk9          \t\n"),
            "/dev/disk9"
        )

        // Disk space check: normal pass, overflow guard, and non-fail-open on invalid/non-existent path.
        let tinyCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: tmp, requiredBytes: 1024 * 1024)
        XCTAssertTrue(tinyCheck.sufficient)
        XCTAssertNotNil(tinyCheck.availableBytes)
        let overflowCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: tmp, requiredBytes: UInt64.max - 16)
        XCTAssertFalse(overflowCheck.sufficient)
        let missingDir = tmp.appendingPathComponent("does-not-exist-\(UUID().uuidString)", isDirectory: true)
        let missingCheck = UDFMasteringSpec.hasSufficientDiskSpace(at: missingDir, requiredBytes: 1024)
        XCTAssertFalse(missingCheck.sufficient, "hasSufficientDiskSpace must never fail open when volume capacity cannot be queried")
        XCTAssertNil(missingCheck.availableBytes)

        // drutil(1) requires `-drive <selector>` BEFORE the verb (`burn`, `erase`, `status`).
        XCTAssertEqual(
            DRUtilCommandBuilder.burnArguments(imagePath: "/tmp/bd.dmg", speed: 2, verify: true, driveSelector: "PIONEER BD-RW BDR-XD08U"),
            ["-drive", "PIONEER BD-RW BDR-XD08U", "burn", "-verify", "-speed", "2", "/tmp/bd.dmg"]
        )
        XCTAssertEqual(
            DRUtilCommandBuilder.eraseArguments(mode: .quick, driveSelector: "PIONEER BD-RW BDR-XD08U"),
            ["-drive", "PIONEER BD-RW BDR-XD08U", "erase", "quick"]
        )
        XCTAssertEqual(
            DRUtilCommandBuilder.statusXMLArguments(driveSelector: "1"),
            ["-drive", "1", "status", "-xml"]
        )
    }

    func testUDFMasteringRootFlatteningProtectionAndISOValidation() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let discParent = tmp.appendingPathComponent("MY_DISC", isDirectory: true)
        let bdmvDir = discParent.appendingPathComponent("BDMV", isDirectory: true)
        let dvdParent = tmp.appendingPathComponent("MY_DVD", isDirectory: true)
        let videoTSDir = dvdParent.appendingPathComponent("VIDEO_TS", isDirectory: true)
        let emptyDir = tmp.appendingPathComponent("EMPTY_DIR", isDirectory: true)
        let fakeISO = tmp.appendingPathComponent("movie.iso")
        try FileManager.default.createDirectory(at: bdmvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: videoTSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        try Data("ISO9660".utf8).write(to: fakeISO)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mountPoint = tmp.appendingPathComponent("udf_mount", isDirectory: true)

        // Selecting parent containing BDMV/ copies into mountPoint directly.
        let parentBDLayout = try UDFMasteringSpec.resolveMasteringLayout(sourceURL: discParent, requiredFolderName: "BDMV")
        XCTAssertEqual(parentBDLayout, .rootContainsFolder(requiredFolderName: "BDMV"))
        XCTAssertEqual(UDFMasteringSpec.destinationDirectory(in: mountPoint, for: parentBDLayout), mountPoint)

        // Selecting BDMV/ directly wraps into mountPoint/BDMV so disc root is never flattened.
        let directBDLayout = try UDFMasteringSpec.resolveMasteringLayout(sourceURL: bdmvDir, requiredFolderName: "BDMV")
        XCTAssertEqual(directBDLayout, .selectedFolderItself(requiredFolderName: "BDMV"))
        XCTAssertEqual(
            UDFMasteringSpec.destinationDirectory(in: mountPoint, for: directBDLayout),
            mountPoint.appendingPathComponent("BDMV", isDirectory: true)
        )

        // Same root-flattening protection for DVD-Video VIDEO_TS.
        let parentDVDLayout = try UDFMasteringSpec.resolveMasteringLayout(sourceURL: dvdParent, requiredFolderName: "VIDEO_TS")
        XCTAssertEqual(parentDVDLayout, .rootContainsFolder(requiredFolderName: "VIDEO_TS"))
        let directDVDLayout = try UDFMasteringSpec.resolveMasteringLayout(sourceURL: videoTSDir, requiredFolderName: "VIDEO_TS")
        XCTAssertEqual(directDVDLayout, .selectedFolderItself(requiredFolderName: "VIDEO_TS"))
        XCTAssertEqual(
            UDFMasteringSpec.destinationDirectory(in: mountPoint, for: directDVDLayout),
            mountPoint.appendingPathComponent("VIDEO_TS", isDirectory: true)
        )

        // Invalid directories and non-existent paths must fail validation before mastering.
        XCTAssertThrowsError(try UDFMasteringSpec.resolveMasteringLayout(sourceURL: emptyDir, requiredFolderName: "BDMV")) { error in
            XCTAssertEqual(
                error as? DiscMasteringValidationError,
                .missingRequiredStructure(expectedFolder: "BDMV", selectedPath: emptyDir.standardizedFileURL.path)
            )
        }
        XCTAssertThrowsError(try UDFMasteringSpec.resolveMasteringLayout(sourceURL: fakeISO, requiredFolderName: "BDMV")) { error in
            XCTAssertEqual(
                error as? DiscMasteringValidationError,
                .sourceNotDirectory(fakeISO.standardizedFileURL.path)
            )
        }

        // ISO validation & disc capacity check.
        XCTAssertNoThrow(try UDFMasteringSpec.validateISOFile(at: fakeISO))
        XCTAssertThrowsError(try UDFMasteringSpec.validateISOFile(at: emptyDir))
        XCTAssertTrue(UDFMasteringSpec.fitsOnDisc(imageBytes: 20 * 1024 * 1024, discFreeSpaceMB: 25))
        XCTAssertFalse(UDFMasteringSpec.fitsOnDisc(imageBytes: 30 * 1024 * 1024, discFreeSpaceMB: 25))
        XCTAssertFalse(UDFMasteringSpec.fitsOnDisc(imageBytes: 1024, discFreeSpaceMB: 0))
        XCTAssertTrue(UDFMasteringSpec.fitsOnDisc(imageBytes: 1024, discFreeSpaceMB: nil))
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

    // MARK: - BurnJobManager & RipJobManager Safety Guards

    @MainActor
    func testBurnJobManagerRespectsBusyDriveLeaseAndRejectsInvalidSelectors() async throws {
        let coordinator = DriveSessionCoordinator()
        let ripLease = try await coordinator.acquire(driveID: "disk4", role: .ripping)

        let burnManager = BurnJobManager()
        await burnManager.runErase(
            mode: .quick,
            driveID: "disk4",
            coordinator: coordinator,
            driveSelector: "PIONEER BD-RW BDR-XD08U"
        )

        XCTAssertFalse(burnManager.isRunning)
        XCTAssertNotNil(burnManager.lastError)
        let active = await coordinator.currentLease(for: "disk4")
        XCTAssertEqual(active?.id, ripLease.id, "Failed burn acquisition must leave existing ripping lease intact")
        await coordinator.release(ripLease)

        // Reject BSD device names ("disk4") and empty selectors before invoking drutil, releasing lease cleanly.
        await burnManager.runErase(
            mode: .quick,
            driveID: "disk4",
            coordinator: coordinator,
            driveSelector: "disk4"
        )
        XCTAssertFalse(burnManager.isRunning)
        XCTAssertNotNil(burnManager.lastError)
        let afterInvalidBSD = await coordinator.currentLease(for: "disk4")
        XCTAssertNil(afterInvalidBSD, "Lease must be released after rejecting invalid BSD drive selector")

        await burnManager.runErase(
            mode: .quick,
            driveID: "disk4",
            coordinator: coordinator,
            driveSelector: nil
        )
        XCTAssertFalse(burnManager.isRunning)
        XCTAssertNotNil(burnManager.lastError)
        let afterMissingSelector = await coordinator.currentLease(for: "disk4")
        XCTAssertNil(afterMissingSelector, "Lease must be released after rejecting missing drive selector")
    }

    @MainActor
    func testRipJobManagerRejectsSameInputOutputPathWithoutModifyingSource() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let sourceFile = tmp.appendingPathComponent("episode01.mkv")
        let sentinelPayload = Data("ORIGINAL_SOURCE_MUST_SURVIVE".utf8)
        try sentinelPayload.write(to: sourceFile)

        // Relative / unnormalized path pointing to the exact same file.
        let aliasURL = tmp.appendingPathComponent("subdir/../episode01.mkv")
        XCTAssertTrue(RipPathSafety.isSameFile(sourceFile, aliasURL))

        let coordinator = DriveSessionCoordinator()
        let ripManager = RipJobManager()

        await ripManager.runVideoToolboxTranscode(
            inputURL: sourceFile,
            outputURL: aliasURL,
            preset: .archiveHEVC,
            coordinator: coordinator
        )
        XCTAssertFalse(ripManager.isRunning)
        XCTAssertNotNil(ripManager.lastError)
        XCTAssertEqual(try Data(contentsOf: sourceFile), sentinelPayload, "Transcode must never truncate source file in place")

        await ripManager.runLosslessMKVRemux(
            inputPath: sourceFile.path,
            outputMKVURL: aliasURL,
            coordinator: coordinator
        )
        XCTAssertFalse(ripManager.isRunning)
        XCTAssertNotNil(ripManager.lastError)
        XCTAssertEqual(try Data(contentsOf: sourceFile), sentinelPayload, "Remux must never overwrite source file in place")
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
