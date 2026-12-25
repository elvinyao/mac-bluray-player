import Foundation

/// Parses Blu-ray Disc Meta-Data XML files (`BDMV/META/DL/bdmt_*.xml`) with a
/// Japanese-first fallback chain: `bdmt_jpn.xml` -> `bdmt_eng.xml` -> any `bdmt_*.xml` -> volume label.
public struct BDMTParser: Sendable {
    public init() {}

    /// Parse raw XML data from a single `bdmt_<lang>.xml` file.
    public func parse(
        data: Data,
        languageCode: String? = nil,
        metaDirectory: URL? = nil
    ) -> DiscMetadata? {
        let delegate = ParserDelegate(metaDirectory: metaDirectory)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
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
                if let data = try? Data(contentsOf: candidate.url),
                   let parsed = parse(data: data, languageCode: candidate.lang, metaDirectory: metaDir) {
                    return parsed
                }
            }
        }

        return DiscMetadata(title: fallbackVolumeLabel, languageCode: nil)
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
                let resolved = metaDirectory?.appendingPathComponent(href)
                thumbnails.append(
                    DiscThumbnail(
                        filename: href,
                        size: attributeDict["size"],
                        resolvedURL: resolved
                    )
                )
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
