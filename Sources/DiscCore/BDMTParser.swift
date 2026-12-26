import Foundation

/// Parses Blu-ray Disc Meta-Data XML files (`BDMV/META/DL/bdmt_*.xml`) with a
/// Japanese-first fallback chain: `bdmt_jpn.xml` -> `bdmt_eng.xml` -> any `bdmt_*.xml` -> volume label.
public struct BDMTParser: Sendable {
    /// Hard cap on BDMT XML payload size (2 MB) to prevent OOM or special-device read hangs.
    public static let maxXMLBytes = 2 * 1024 * 1024

    public init() {}

    /// Parse raw XML data from a single `bdmt_<lang>.xml` file.
    public func parse(
        data: Data,
        languageCode: String? = nil,
        metaDirectory: URL? = nil
    ) -> DiscMetadata? {
        guard !data.isEmpty, data.count <= Self.maxXMLBytes else {
            return nil
        }

        let delegate = ParserDelegate(metaDirectory: metaDirectory)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            return nil
        }

        let trimmedTitle = delegate.titleName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else {
            return nil
        }

        return DiscMetadata(
            title: trimmedTitle,
            languageCode: languageCode,
            setNumber: delegate.setNumber,
            totalSets: delegate.numSets,
            thumbnails: delegate.thumbnails
        )
    }

    /// Inspect a mounted Blu-ray root (containing `BDMV/META/DL/`) using the preferred language chain,
    /// falling back to `fallbackVolumeLabel` if no valid BDMT XML exists.
    public func resolveMetadata(
        discRoot: URL,
        preferredLanguages: [String] = ["jpn", "eng"],
        fallbackVolumeLabel: String
    ) -> DiscMetadata {
        let metaDir = discRoot
            .appendingPathComponent("BDMV", isDirectory: true)
            .appendingPathComponent("META", isDirectory: true)
            .appendingPathComponent("DL", isDirectory: true)

        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: metaDir, includingPropertiesForKeys: nil) {
            let xmlFiles = files.filter {
                let name = $0.lastPathComponent.lowercased()
                return name.hasPrefix("bdmt_") && name.hasSuffix(".xml")
            }

            // Build priority list: preferredLanguages first, then any remaining bdmt_*.xml sorted alphabetically.
            var orderedCandidates: [(url: URL, lang: String)] = []
            var seen = Set<URL>()

            for lang in preferredLanguages {
                let targetName = "bdmt_\(lang.lowercased()).xml"
                if let match = xmlFiles.first(where: { $0.lastPathComponent.lowercased() == targetName }) {
                    orderedCandidates.append((match, lang.lowercased()))
                    seen.insert(match)
                }
            }

            for file in xmlFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where !seen.contains(file) {
                let name = file.lastPathComponent.lowercased()
                let lang = String(name.dropFirst("bdmt_".count).dropLast(".xml".count))
                orderedCandidates.append((file, lang))
            }

            for candidate in orderedCandidates {
                guard Self.isContained(fileURL: candidate.url, within: metaDir),
                      let data = Self.readBoundedXMLData(at: candidate.url),
                      let parsed = parse(data: data, languageCode: candidate.lang, metaDirectory: metaDir) else {
                    continue
                }
                return parsed
            }
        }

        return DiscMetadata(title: fallbackVolumeLabel, languageCode: nil)
    }

    /// Verifies that `fileURL`, after resolving symlinks and standardizing `..` segments,
    /// resides strictly inside `directory`.
    internal static func isContained(fileURL: URL, within directory: URL) -> Bool {
        let canonicalBase = directory.resolvingSymlinksInPath().standardizedFileURL
        let canonicalTarget = fileURL.resolvingSymlinksInPath().standardizedFileURL
        let basePath = canonicalBase.path.hasSuffix("/") ? canonicalBase.path : (canonicalBase.path + "/")
        return canonicalTarget.path.hasPrefix(basePath) && canonicalTarget.path != canonicalBase.path
    }

    /// Resolves a `<thumbnail href="...">` strictly inside `metaDirectory`, rejecting path traversal,
    /// absolute paths, and symlinks escaping `BDMV/META/DL/`.
    internal static func safeThumbnailURL(href: String, metaDirectory: URL) -> URL? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return nil
        }
        let candidate = metaDirectory.appendingPathComponent(trimmed)
        guard isContained(fileURL: candidate, within: metaDirectory) else {
            return nil
        }
        return candidate.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func readBoundedXMLData(at url: URL) -> Data? {
        let canonicalURL = url.resolvingSymlinksInPath().standardizedFileURL
        guard let values = try? canonicalURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        if let fileSize = values.fileSize, fileSize > maxXMLBytes {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: canonicalURL) else {
            return nil
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxXMLBytes + 1),
              data.count <= maxXMLBytes else {
            return nil
        }
        return data
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        let metaDirectory: URL?
        var titleName = ""
        var setNumber: Int?
        var numSets: Int?
        var thumbnails: [DiscThumbnail] = []

        private var elementStack: [String] = []
        private var currentText = ""

        init(metaDirectory: URL?) {
            self.metaDirectory = metaDirectory
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let localName = elementName.lowercased()
            elementStack.append(localName)
            currentText = ""

            if localName == "thumbnail", let href = attributeDict["href"], !href.isEmpty {
                if let metaDirectory {
                    guard let safeURL = BDMTParser.safeThumbnailURL(href: href, metaDirectory: metaDirectory) else {
                        return
                    }
                    thumbnails.append(
                        DiscThumbnail(
                            filename: href,
                            size: attributeDict["size"],
                            resolvedURL: safeURL
                        )
                    )
                } else {
                    thumbnails.append(
                        DiscThumbnail(
                            filename: href,
                            size: attributeDict["size"],
                            resolvedURL: nil
                        )
                    )
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            currentText += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let localName = elementName.lowercased()
            let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : nil
            let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

            if localName == "name" && parent == "title" && titleName.isEmpty && !value.isEmpty {
                titleName = value
            } else if localName == "setnumber" && parent == "title", let parsed = Int(value) {
                setNumber = parsed
            } else if localName == "numsets" && parent == "title", let parsed = Int(value) {
                numSets = parsed
            }

            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
            currentText = ""
        }
    }
}
