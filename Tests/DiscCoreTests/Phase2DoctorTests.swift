import DiscCore
import Foundation
import XCTest

final class Phase2DoctorTests: XCTestCase {
    // MARK: - MachOInspector

    func testMachOInspectorThinAndUniversalHeaders() {
        // Thin arm64 (little-endian MH_MAGIC_64 = 0xFEEDFACF, CPU_TYPE_ARM64 = 0x0100000C)
        let arm64Bytes: [UInt8] = [
            0xCF, 0xFA, 0xED, 0xFE,
            0x0C, 0x00, 0x00, 0x01
        ]
        XCTAssertEqual(MachOInspector.architectures(fromHeaderData: Data(arm64Bytes)), [.arm64])

        // Thin x86_64 (CPU_TYPE_X86_64 = 0x01000007)
        let x86Bytes: [UInt8] = [
            0xCF, 0xFA, 0xED, 0xFE,
            0x07, 0x00, 0x00, 0x01
        ]
        XCTAssertEqual(MachOInspector.architectures(fromHeaderData: Data(x86Bytes)), [.x86_64])

        // Universal Fat binary (big-endian FAT_MAGIC = 0xCAFEBABE, nfat_arch = 2, 20-byte fat_arch entries)
        var fatBytes: [UInt8] = [
            0xCA, 0xFE, 0xBA, 0xBE,
            0x00, 0x00, 0x00, 0x02
        ]
        // Entry 0: x86_64 (big-endian 0x01000007) + 16 pad bytes
        fatBytes += [0x01, 0x00, 0x00, 0x07] + Array(repeating: 0, count: 16)
        // Entry 1: arm64 (big-endian 0x0100000C) + 16 pad bytes
        fatBytes += [0x01, 0x00, 0x00, 0x0C] + Array(repeating: 0, count: 16)

        XCTAssertEqual(MachOInspector.architectures(fromHeaderData: Data(fatBytes)), [.arm64, .x86_64])

        // Non-zero-based Data slice must index relative to data.startIndex without trapping.
        let prefixed = Data([0xAA, 0xBB, 0xCC] + arm64Bytes)
        let slice = prefixed.dropFirst(3)
        XCTAssertEqual(slice.startIndex, 3)
        XCTAssertEqual(MachOInspector.architectures(fromHeaderData: slice), [.arm64])

        // Prerelease version strings must not misparse numeric suffixes as minor version.
        XCTAssertEqual(SemanticVersion.parse("1.0-beta.2"), SemanticVersion(major: 1, minor: 0, patch: 0))
    }

    func testHomebrewLibAACSVersionAndArchEvaluation() {
        let parsed012 = MachOInspector.extractHomebrewCellarVersion(
            fromResolvedPath: "/opt/homebrew/Cellar/libaacs/0.12.0/lib/libaacs.0.dylib",
            formulaName: "libaacs"
        )
        XCTAssertEqual(parsed012, SemanticVersion(major: 0, minor: 12, patch: 0))
        XCTAssertEqual(EnvironmentDoctor.evaluateLibAACSVersion(parsed012, architectures: [.arm64]).severity, .ok)

        let parsedOld = SemanticVersion.parse("0.11.1")
        XCTAssertEqual(EnvironmentDoctor.evaluateLibAACSVersion(parsedOld, architectures: [.arm64]).severity, .warning)
        XCTAssertEqual(EnvironmentDoctor.evaluateLibAACSVersion(parsed012, architectures: [.x86_64]).severity, .error)
        // Fail-closed: empty/corrupt Mach-O architectures must NEVER report .ok.
        XCTAssertEqual(EnvironmentDoctor.evaluateLibAACSVersion(parsed012, architectures: []).severity, .error)

        let prefixes = EnvironmentDoctor.homebrewSearchPrefixes(environment: ["HOMEBREW_PREFIX": "/custom/brew"])
        XCTAssertEqual(prefixes.first, "/custom/brew")
        XCTAssertTrue(prefixes.contains("/opt/homebrew"))
        XCTAssertTrue(prefixes.contains("/usr/local"))

        // Verify real Homebrew libaacs / libdvdcss installed on CI arm64 runner contain arm64 slice.
        if FileManager.default.fileExists(atPath: DecryptionBridge.defaultHomebrewAACS) {
            let archs = MachOInspector.architectures(atPath: DecryptionBridge.defaultHomebrewAACS)
            XCTAssertTrue(archs.contains(.arm64), "Installed Homebrew libaacs must include arm64 slice")
        }
    }

    // MARK: - KeyDBInspector

    func testKeyDBInspectorParsingAndImport() throws {
        let sample = """
        ; Sample KEYDB.cfg
        | PK | 0x00000000000000000000000000000001
        | PK | 0x00000000000000000000000000000002
        | HC | 0xAABBCCDDEEFF
        | DK | 0x11223344556677889900AABBCCDDEEFF
        0x1111111111111111111111111111111111111111 = TEST_DISC_JP | D | 2026-01-01 | V | 0x2222
        0x3333333333333333333333333333333333333333 = CONCERT_LIVE | D | 2026-02-01 | V | 0x4444
        """
        let counts = KeyDBInspector.parseKeyDBText(sample)
        XCTAssertEqual(counts.pk, 2)
        XCTAssertEqual(counts.hc, 1)
        XCTAssertEqual(counts.discs, 2)
        let fullCounts = KeyDBInspector.parseKeyDBEntries(sample)
        XCTAssertEqual(fullCounts.dk, 1)

        // Device-key-only KEYDB must still report hasUsableKeys == true.
        let dkOnly = KeyDBStatus(fileURL: nil, exists: true, deviceKeyCount: 1)
        XCTAssertTrue(dkOnly.hasUsableKeys)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let src = tmpDir.appendingPathComponent("source.cfg")
        let dst = tmpDir.appendingPathComponent("nested/KEYDB.cfg")
        try Data(sample.utf8).write(to: src)

        let imported = try KeyDBInspector.importKeyDB(from: src, destinationURL: dst)
        XCTAssertTrue(imported.exists)
        XCTAssertTrue(imported.hasUsableKeys)
        XCTAssertEqual(imported.discEntryCount, 2)
        XCTAssertEqual(imported.processingKeyCount, 2)
        XCTAssertEqual(imported.deviceKeyCount, 1)

        // Re-importing the already-installed destination file into itself must NOT destroy it.
        let selfImported = try KeyDBInspector.importKeyDB(from: dst, destinationURL: dst)
        XCTAssertTrue(selfImported.exists)
        XCTAssertEqual(selfImported.discEntryCount, 2)

        // Failed import from missing source must leave existing destination file intact.
        let missingSrc = tmpDir.appendingPathComponent("does_not_exist.cfg")
        XCTAssertThrowsError(try KeyDBInspector.importKeyDB(from: missingSrc, destinationURL: dst))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.path))

        // Non-UTF-8 (ISO-Latin-1 / FindVUK) KEYDB file must decode via .isoLatin1 fallback.
        let latin1URL = tmpDir.appendingPathComponent("latin1_KEYDB.cfg")
        var latin1Bytes = Data("; Caf".utf8)
        latin1Bytes.append(0xE9) // 'é' in ISO-8859-1 (invalid UTF-8)
        latin1Bytes.append(Data("\n| DK | 0xAABBCCDD\n".utf8))
        try latin1Bytes.write(to: latin1URL)
        let latin1Status = KeyDBInspector.inspect(fileURL: latin1URL)
        XCTAssertTrue(latin1Status.exists)
        XCTAssertTrue(latin1Status.hasUsableKeys)
        XCTAssertEqual(latin1Status.deviceKeyCount, 1)
    }

    // MARK: - MakeMKVRobotParser

    func testMakeMKVRobotParserHealthyPioneerLibreDrive() {
        let output = """
        MSG:1005,0,1,"MakeMKV v1.18.1 darwin(arm64-release) started","%1 started","MakeMKV v1.18.1 darwin(arm64-release)"
        MSG:1004,0,1,"LibreDrive Information - Status: Enabled","LibreDrive Information - Status: Enabled"
        MSG:1004,0,1,"Drive platform: RS8B11","Drive platform: RS8B11"
        MSG:1004,0,1,"Firmware type: Original (unpatched)","Firmware type: Original (unpatched)"
        MSG:1004,0,1,"Highest AACS version: 82","Highest AACS version: 82"
        DRV:0,2,999,1,"BD-RE PIONEER BD-RW   BDR-XD08U 1.01","JP_ANIME_VOL1","/dev/rdisk4"
        DRV:1,256,999,0,"","",""
        """

        let report = MakeMKVRobotParser.parse(output: output)
        XCTAssertTrue(report.isInstalled)
        XCTAssertTrue(report.isHealthy)
        XCTAssertEqual(report.version, "v1.18.1")
        XCTAssertFalse(report.isEvaluationExpired)
        XCTAssertNil(report.errorSummary)
        XCTAssertEqual(report.drives.count, 1)
        XCTAssertEqual(report.drives.first?.libreDriveStatus, .enabled)
        XCTAssertEqual(report.drives.first?.highestAACSVersion, 82)
        XCTAssertEqual(report.drives.first?.isStrictRPC2Mechanism, false)
    }

    func testMakeMKVRobotParserExpiredBetaKeyAndMatshitaDrive() {
        let output = """
        MSG:1005,0,1,"MakeMKV v1.17.8 darwin(arm64-release) started","%1 started","MakeMKV v1.17.8 darwin(arm64-release)"
        MSG:5050,0,0,"Evaluation period has expired, shareware functionality unavailable.","Evaluation period has expired"
        DRV:0,2,999,1,"BD-RE MATSHITA BD-MLT UJ272 1.00","","/dev/rdisk5"
        """

        let report = MakeMKVRobotParser.parse(output: output)
        XCTAssertTrue(report.isEvaluationExpired)
        XCTAssertFalse(report.isHealthy)
        XCTAssertNotNil(report.errorSummary)
        XCTAssertEqual(report.drives.count, 1)
        XCTAssertEqual(report.drives.first?.isStrictRPC2Mechanism, true)
        XCTAssertEqual(report.drives.first?.libreDriveStatus, .disabled)
        XCTAssertTrue(report.drives.first?.uhdGuidance.contains("RPC-2") ?? false)
    }

    func testMakeMKVRobotParserTimeoutCrashNotEnabledAndCSVEscapes() {
        XCTAssertEqual(
            MakeMKVProbeRunner.probeArguments,
            ["-r", "--cache=1", "--progress=-same", "info", "disc:9999"]
        )

        let timeoutReport = MakeMKVRobotParser.parse(output: "", timedOut: true)
        XCTAssertTrue(timeoutReport.timedOut)
        XCTAssertFalse(timeoutReport.isHealthy)
        XCTAssertNotNil(timeoutReport.errorSummary)
        XCTAssertFalse(EnvironmentDoctor.isMakeMKVActiveReady(libraryOK: true, probe: timeoutReport))

        // Non-zero exit code with no startup banner or signal crash must mark unhealthy.
        let emptyExitReport = MakeMKVRobotParser.parse(output: "", timedOut: false, exitCode: 1)
        XCTAssertFalse(emptyExitReport.isHealthy)
        XCTAssertNotNil(emptyExitReport.errorSummary)

        let crashedReport = MakeMKVRobotParser.parse(output: "", timedOut: false, exitCode: 139)
        XCTAssertFalse(crashedReport.isHealthy)
        XCTAssertNotNil(crashedReport.errorSummary)
        XCTAssertFalse(EnvironmentDoctor.isMakeMKVActiveReady(libraryOK: true, probe: crashedReport))

        let startupThenSigsegv = """
        MSG:1005,0,1,"MakeMKV v2.1.0 darwin(arm64-release) started","%1 started","MakeMKV v2.1.0 darwin(arm64-release)"
        """
        let signalCrashReport = MakeMKVRobotParser.parse(
            output: startupThenSigsegv,
            timedOut: false,
            exitCode: 11,
            terminatedBySignal: true
        )
        XCTAssertFalse(signalCrashReport.isHealthy)
        XCTAssertNotNil(signalCrashReport.errorSummary)

        // A startup banner alone must not excuse a non-zero exit: makemkvcon failed before probing drives.
        let bannerOnlyReport = MakeMKVRobotParser.parse(output: startupThenSigsegv, exitCode: 1)
        XCTAssertEqual(bannerOnlyReport.version, "v2.1.0")
        XCTAssertFalse(bannerOnlyReport.isHealthy)
        XCTAssertNotNil(bannerOnlyReport.errorSummary)
        XCTAssertFalse(EnvironmentDoctor.isMakeMKVActiveReady(libraryOK: true, probe: bannerOnlyReport))

        // Either `MSG:5010` or a `DRV:` line on its own proves the dummy-disc probe was reached.
        for evidence in [#"MSG:5010,0,0,"Failed to open disc","Failed to open disc""#, #"DRV:0,256,999,0,"","","""#] {
            let report = MakeMKVRobotParser.parse(output: startupThenSigsegv + "\n" + evidence, exitCode: 1)
            XCTAssertTrue(report.isHealthy, "Expected healthy probe with evidence: \(evidence)")
        }

        // Clean startup followed by expected "Failed to open disc" on dummy target (`disc:9999` / `list`)
        // commonly exits non-zero (e.g. 1 or 255) on real Macs and MUST still report healthy.
        let dummyDiscOutput = """
        MSG:1005,0,1,"MakeMKV v2.1.0 darwin(arm64-release) started","%1 started","MakeMKV v2.1.0 darwin(arm64-release)"
        DRV:0,256,999,0,"","",""
        MSG:5010,0,0,"Failed to open disc","Failed to open disc"
        TCOUNT:0
        """
        for expectedProbeExit: Int32 in [0, 1, 10, 255] {
            let okReport = MakeMKVRobotParser.parse(
                output: dummyDiscOutput,
                timedOut: false,
                exitCode: expectedProbeExit,
                terminatedBySignal: false
            )
            XCTAssertTrue(okReport.isHealthy, "Expected clean startup with dummy-disc exit \(expectedProbeExit) to be healthy")
            XCTAssertNil(okReport.errorSummary)
            XCTAssertEqual(okReport.version, "v2.1.0")
            XCTAssertTrue(EnvironmentDoctor.isMakeMKVActiveReady(libraryOK: true, probe: okReport))
        }

        // "Status: Not enabled" must map to .disabled (never falsely .enabled).
        let notEnabledOutput = """
        MSG:1004,0,1,"LibreDrive Information - Status: Not enabled","LibreDrive Information - Status: Not enabled"
        DRV:0,2,999,1,"BD-RE PIONEER BD-RW BDR-XD08U 1.01","DISC","/dev/rdisk4"
        """
        let notEnabledReport = MakeMKVRobotParser.parse(output: notEnabledOutput)
        XCTAssertEqual(notEnabledReport.drives.first?.libreDriveStatus, .disabled)

        // Escaped quotes inside CSV fields must not break field splitting.
        let fields = MakeMKVRobotParser.parseCSVFields(#"1004,0,1,"Drive \"A\", rev 1","raw""#)
        XCTAssertEqual(fields.count, 5)
        XCTAssertEqual(fields[3], #"Drive "A", rev 1"#)
    }

    // MARK: - OpticalHardwareInspector & DecryptionErrorAdvisor

    func testStrictRPC2Detection() {
        XCTAssertTrue(OpticalHardwareInspector.isStrictRPC2Mechanism(vendor: "MATSHITA", model: "BD-MLT UJ272"))
        XCTAssertTrue(OpticalHardwareInspector.isStrictRPC2Mechanism(model: "Panasonic UJ-262"))
        XCTAssertFalse(OpticalHardwareInspector.isStrictRPC2Mechanism(vendor: "PIONEER", model: "BD-RW BDR-XD08U"))
    }

    func testDecryptionErrorAdvisorMappings() {
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Evaluation period has expired"))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "MSG:5050,0,0,expired"))
        XCTAssertNil(DecryptionErrorAdvisor.advise(rawError: "Failed to open 05050.mpls"), "05050.mpls must not false-match MakeMKV 5050")

        // BD_AACS_MMC_FAILED == -6, BD_AACS_CERT_REVOKED == -5.
        let mmcAdvice = DecryptionErrorAdvisor.advise(rawError: "AACS error", aacsErrorCode: -6)
        XCTAssertTrue(mmcAdvice?.title.contains("MMC") ?? false)
        let revokedAdvice = DecryptionErrorAdvisor.advise(rawError: "AACS error", aacsErrorCode: -5)
        XCTAssertTrue(revokedAdvice?.title.contains("MakeMKV") ?? false)

        // TCC EPERM must NOT be masked when isUHD == true.
        let uhdEperm = DecryptionErrorAdvisor.advise(rawError: "Operation not permitted (EPERM)", isUHD: true)
        XCTAssertTrue(uhdEperm?.title.contains("TCC") ?? false)

        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Host certificate revoked", isUHD: true))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "ILLEGAL REQUEST: MEDIA REGION CODE IS MISMATCHED"))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Failed to open dvd://"))
    }

    func testFullDiagnosticsSmokeTest() async {
        let report = await EnvironmentDoctor().runFullDiagnostics(drives: [], runMakeMKVProbe: false)
        XCTAssertEqual(report.capabilities.count, 4)
        XCTAssertTrue(report.items.contains(where: { $0.id == "libmpv" && $0.severity == .ok }))
        XCTAssertTrue(report.items.contains(where: { $0.id == "libbluray" && $0.severity == .ok }))
        XCTAssertTrue(report.items.contains(where: { $0.id == "bdj-java" }))
    }

    func testBDJCapabilityRequiresBothCompatibleJDKAndJARs() {
        let okJava = EnvironmentDoctor.evaluateBDJJavaVersion(17, architectures: [.arm64])
        let missingJars = DiagnosticItem(id: "bdj-jars", title: "JARs", severity: .info, summary: "missing")
        let okJars = DiagnosticItem(id: "bdj-jars", title: "JARs", severity: .ok, summary: "ready")

        XCTAssertNotEqual(EnvironmentDoctor.evaluateBDJCapability(javaItem: okJava, jarItem: missingJars).severity, .ok)
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJCapability(javaItem: okJava, jarItem: okJars).severity, .ok)

        let java24 = EnvironmentDoctor.evaluateBDJJavaVersion(24, architectures: [.arm64])
        XCTAssertEqual(EnvironmentDoctor.evaluateBDJCapability(javaItem: java24, jarItem: okJars).severity, .error)
    }

    func testKeyDBDiagnosticGreenWhenMakeMKVReady() {
        let missingKeyDB = KeyDBStatus(fileURL: nil, exists: false)
        let withMakeMKV = EnvironmentDoctor.evaluateKeyDBStatus(missingKeyDB, makeMKVReady: true)
        XCTAssertEqual(withMakeMKV.severity, .ok)
        XCTAssertTrue(withMakeMKV.summary.contains("MakeMKV"))
        XCTAssertTrue(withMakeMKV.detail?.contains("AACS") ?? false)

        let withoutMakeMKV = EnvironmentDoctor.evaluateKeyDBStatus(missingKeyDB, makeMKVReady: false)
        XCTAssertEqual(withoutMakeMKV.severity, .info)
    }
}
