import Foundation

/// CPU architecture slices parsed from a Mach-O thin or universal (fat) binary header.
public enum MachOArchitecture: String, Sendable, Codable, Equatable, Hashable {
    case arm64 = "arm64"
    case x86_64 = "x86_64"
    case other = "other"
}

/// Lightweight semantic version triple (e.g., `0.12.0`).
public struct SemanticVersion: Sendable, Codable, Equatable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }

    public static func parse(_ raw: String) -> SemanticVersion? {
        let withoutRev = raw.split(separator: "_").first.map(String.init) ?? raw
        let core = withoutRev.split(separator: "-").first.map(String.init) ?? withoutRev
        let rawParts = core.split(separator: ".")
        guard rawParts.count >= 2 else { return nil }
        var parts: [Int] = []
        for part in rawParts {
            guard let val = Int(part) else { return nil }
            parts.append(val)
        }
        return SemanticVersion(
            major: parts[0],
            minor: parts[1],
            patch: parts.count >= 3 ? parts[2] : 0
        )
    }
}

/// Pure-Swift Mach-O header and Homebrew Cellar version inspector for verifying `arm64` dynamic libraries.
public enum MachOInspector {
    private static let mhMagic64LE: UInt32 = 0xFEEDFACF
    private static let mhCigam64: UInt32 = 0xCFFAEDFE
    private static let fatMagicBE: UInt32 = 0xCAFEBABE
    private static let fatMagic64BE: UInt32 = 0xCAFEBABF

    private static let cpuTypeX86_64: UInt32 = 0x0100_0007
    private static let cpuTypeARM64: UInt32 = 0x0100_000C

    /// Inspects a file on disk (resolving symlinks) and returns its Mach-O architectures.
    public static func architectures(atPath path: String) -> Set<MachOArchitecture> {
        let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let handle = try? FileHandle(forReadingFrom: resolvedURL),
              let headerData = try? handle.read(upToCount: 4096) else {
            return []
        }
        try? handle.close()
        return architectures(fromHeaderData: headerData)
    }

    /// Parses Mach-O thin or universal (fat) architectures from raw header bytes.
    public static func architectures(fromHeaderData data: Data) -> Set<MachOArchitecture> {
        guard data.count >= 8 else { return [] }

        let magicLE = readUInt32LE(data, offset: 0)
        let magicBE = readUInt32BE(data, offset: 0)

        // Thin 64-bit little-endian Mach-O (standard Apple Silicon arm64 or Intel x86_64).
        if magicLE == mhMagic64LE {
            let cpuType = readUInt32LE(data, offset: 4)
            return [mapCPUType(cpuType)]
        }

        // Thin 64-bit big-endian Mach-O (defensive).
        if magicLE == mhCigam64 {
            let cpuType = readUInt32BE(data, offset: 4)
            return [mapCPUType(cpuType)]
        }

        // Universal (Fat) 32-bit header: big-endian magic + nfat_arch + 20-byte fat_arch entries.
        if magicBE == fatMagicBE {
            let count = Int(readUInt32BE(data, offset: 4))
            guard count > 0, count <= 32 else { return [] }
            var result: Set<MachOArchitecture> = []
            for idx in 0..<count {
                let entryOffset = 8 + idx * 20
                guard entryOffset + 4 <= data.count else { break }
                let cpuType = readUInt32BE(data, offset: entryOffset)
                result.insert(mapCPUType(cpuType))
            }
            return result
        }

        // Universal (Fat) 64-bit header: big-endian magic + nfat_arch + 32-byte fat_arch_64 entries.
        if magicBE == fatMagic64BE {
            let count = Int(readUInt32BE(data, offset: 4))
            guard count > 0, count <= 32 else { return [] }
            var result: Set<MachOArchitecture> = []
            for idx in 0..<count {
                let entryOffset = 8 + idx * 32
                guard entryOffset + 4 <= data.count else { break }
                let cpuType = readUInt32BE(data, offset: entryOffset)
                result.insert(mapCPUType(cpuType))
            }
            return result
        }

        return []
    }

    /// Extracts a Homebrew Cellar package version from a resolved dylib path, e.g.:
    /// `/opt/homebrew/Cellar/libaacs/0.12.0/lib/libaacs.0.dylib` -> `0.12.0`.
    public static func extractHomebrewCellarVersion(fromResolvedPath path: String, formulaName: String) -> SemanticVersion? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard let cellarIdx = components.firstIndex(of: "Cellar"),
              cellarIdx + 2 < components.count,
              components[cellarIdx + 1].lowercased() == formulaName.lowercased() else {
            return nil
        }
        return SemanticVersion.parse(components[cellarIdx + 2])
    }

    /// Resolves symlinks for a dylib path and extracts its Homebrew Cellar version if applicable.
    public static func homebrewVersion(atPath path: String, formulaName: String) -> SemanticVersion? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return extractHomebrewCellarVersion(fromResolvedPath: resolved, formulaName: formulaName)
    }

    private static func mapCPUType(_ cpuType: UInt32) -> MachOArchitecture {
        switch cpuType {
        case cpuTypeARM64: return .arm64
        case cpuTypeX86_64: return .x86_64
        default: return .other
        }
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        let b0 = UInt32(data[base])
        let b1 = UInt32(data[base + 1]) << 8
        let b2 = UInt32(data[base + 2]) << 16
        let b3 = UInt32(data[base + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        let b0 = UInt32(data[base]) << 24
        let b1 = UInt32(data[base + 1]) << 16
        let b2 = UInt32(data[base + 2]) << 8
        let b3 = UInt32(data[base + 3])
        return b0 | b1 | b2 | b3
    }
}
