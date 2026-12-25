import Foundation

/// Parsed summary of a user-supplied `KEYDB.cfg` file (AACS 1.x only).
public struct KeyDBStatus: Sendable, Codable, Equatable {
    public let fileURL: URL?
    public let exists: Bool
    public let processingKeyCount: Int
    public let hostCertificateCount: Int
    public let discEntryCount: Int
    public let modifiedAt: Date?
    public let isStale: Bool

    public init(
        fileURL: URL?,
        exists: Bool,
        processingKeyCount: Int = 0,
        hostCertificateCount: Int = 0,
        discEntryCount: Int = 0,
        modifiedAt: Date? = nil,
        isStale: Bool = false
    ) {
        self.fileURL = fileURL
        self.exists = exists
        self.processingKeyCount = processingKeyCount
        self.hostCertificateCount = hostCertificateCount
        self.discEntryCount = discEntryCount
        self.modifiedAt = modifiedAt
        self.isStale = isStale
    }

    public var hasUsableKeys: Bool {
        exists && (processingKeyCount > 0 || discEntryCount > 0)
    }
}

/// Inspects and imports user-provided `KEYDB.cfg` files into `~/Library/Preferences/aacs/KEYDB.cfg`.
/// Note: This app never bundles or downloads copyrighted AACS keys.
public enum KeyDBInspector {
    /// Standard macOS destination read by `libaacs`.
    public static func defaultDestinationURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Preferences", isDirectory: true)
            .appendingPathComponent("aacs", isDirectory: true)
            .appendingPathComponent("KEYDB.cfg")
    }

    /// Candidate `KEYDB.cfg` locations checked in `libaacs 0.12.0` search order (`$AACS_HOME`, macOS Preferences, XDG).
    public static func candidateURLs(environment: [String: String] = ProcessInfo.processInfo.environment) -> [URL] {
        var urls: [URL] = []
        if let aacsHome = environment["AACS_HOME"], !aacsHome.isEmpty {
            urls.append(URL(fileURLWithPath: aacsHome, isDirectory: true).appendingPathComponent("KEYDB.cfg"))
        }
        urls.append(defaultDestinationURL())
        urls.append(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config", isDirectory: true)
                .appendingPathComponent("aacs", isDirectory: true)
                .appendingPathComponent("KEYDB.cfg")
        )
        return urls
    }

    /// Locates and inspects the first existing `KEYDB.cfg` on disk.
    public static func inspectInstalled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        referenceDate: Date = Date()
    ) -> KeyDBStatus {
        let fm = FileManager.default
        for url in candidateURLs(environment: environment) {
            if fm.fileExists(atPath: url.path) {
                return inspect(fileURL: url, referenceDate: referenceDate)
            }
        }
        return KeyDBStatus(fileURL: nil, exists: false)
    }

    /// Inspects a specific `KEYDB.cfg` file.
    public static func inspect(fileURL: URL, referenceDate: Date = Date()) -> KeyDBStatus {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path),
              let content = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return KeyDBStatus(fileURL: fileURL, exists: false)
        }

        let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
        let modifiedAt = attrs?[.modificationDate] as? Date
        let staleThreshold: TimeInterval = 180 * 24 * 3600
        let isStale = modifiedAt.map { referenceDate.timeIntervalSince($0) > staleThreshold } ?? false

        let counts = parseKeyDBText(content)
        return KeyDBStatus(
            fileURL: fileURL,
            exists: true,
            processingKeyCount: counts.pk,
            hostCertificateCount: counts.hc,
            discEntryCount: counts.discs,
            modifiedAt: modifiedAt,
            isStale: isStale
        )
    }

    /// Pure text parser counting Processing Keys (`| PK |`), Host Certs (`| HC |`), and Disc VUK entries (`0x... = ...`).
    public static func parseKeyDBText(_ text: String) -> (pk: Int, hc: Int, discs: Int) {
        var pk = 0
        var hc = 0
        var discs = 0

        text.enumerateLines { rawLine, _ in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix(";") else { return }

            if line.hasPrefix("| PK |") || line.hasPrefix("|PK|") {
                pk += 1
            } else if line.hasPrefix("| HC |") || line.hasPrefix("|HC|") {
                hc += 1
            } else if line.hasPrefix("0x") || line.hasPrefix("0X") {
                if line.contains("=") {
                    discs += 1
                }
            }
        }
        return (pk, hc, discs)
    }

    /// Copies a user-selected `KEYDB.cfg` into `~/Library/Preferences/aacs/KEYDB.cfg`.
    public static func importKeyDB(from sourceURL: URL, destinationURL: URL = defaultDestinationURL()) throws -> KeyDBStatus {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try fm.copyItem(at: sourceURL, to: destinationURL)
        return inspect(fileURL: destinationURL)
    }
}
