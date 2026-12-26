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
        0x1111111111111111111111111111111111111111 = TEST_DISC_JP | D | 2026-01-01 | V | 0x2222
        0x3333333333333333333333333333333333333333 = CONCERT_LIVE | D | 2026-02-01 | V | 0x4444
        """
        let counts = KeyDBInspector.parseKeyDBText(sample)
        XCTAssertEqual(counts.pk, 2)
        XCTAssertEqual(counts.hc, 1)
        XCTAssertEqual(counts.discs, 2)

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
        XCTAssertNotNil(report.errorSummary)
        XCTAssertEqual(report.drives.count, 1)
        XCTAssertEqual(report.drives.first?.isStrictRPC2Mechanism, true)
        XCTAssertEqual(report.drives.first?.libreDriveStatus, .disabled)
        XCTAssertTrue(report.drives.first?.uhdGuidance.contains("RPC-2") ?? false)
    }

    func testMakeMKVRobotParserTimeout() {
        let report = MakeMKVRobotParser.parse(output: "", timedOut: true)
        XCTAssertTrue(report.timedOut)
        XCTAssertNotNil(report.errorSummary)
    }

    // MARK: - OpticalHardwareInspector & DecryptionErrorAdvisor

    func testStrictRPC2Detection() {
        XCTAssertTrue(OpticalHardwareInspector.isStrictRPC2Mechanism(vendor: "MATSHITA", model: "BD-MLT UJ272"))
        XCTAssertTrue(OpticalHardwareInspector.isStrictRPC2Mechanism(model: "Panasonic UJ-262"))
        XCTAssertFalse(OpticalHardwareInspector.isStrictRPC2Mechanism(vendor: "PIONEER", model: "BD-RW BDR-XD08U"))
    }

    func testDecryptionErrorAdvisorMappings() {
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Evaluation period has expired"))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "AACS MMC Failure", aacsErrorCode: -5))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Host certificate revoked", isUHD: true))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "ILLEGAL REQUEST: MEDIA REGION CODE IS MISMATCHED"))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Operation not permitted (EPERM)"))
        XCTAssertNotNil(DecryptionErrorAdvisor.advise(rawError: "Failed to open dvd://"))
    }

    func testFullDiagnosticsSmokeTest() async {
        let report = await EnvironmentDoctor().runFullDiagnostics(drives: [], runMakeMKVProbe: false)
        XCTAssertEqual(report.capabilities.count, 4)
        XCTAssertTrue(report.items.contains(where: { $0.id == "libmpv" && $0.severity == .ok }))
        XCTAssertTrue(report.items.contains(where: { $0.id == "libbluray" && $0.severity == .ok }))
        XCTAssertTrue(report.items.contains(where: { $0.id == "bdj-java" }))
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
