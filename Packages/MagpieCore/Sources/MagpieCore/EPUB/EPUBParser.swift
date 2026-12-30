import Foundation
import ZIPFoundation

public struct EPUBParser: Sendable {
    public init() {}

    public func inspect(at epubURL: URL) throws -> EPUBBookSummary {
        let archive = try openArchive(at: epubURL)
        let opfPath = try readContainerOPFPath(from: archive)
        guard let opfData = try readEntryData(path: opfPath, in: archive) else {
            throw EPUBError.missingPackageDocument(opfPath)
        }

        let opfBase = parentDirectory(of: opfPath)
        let opf = try parseOPF(data: opfData, baseDirectory: opfBase)
        guard !opf.spinePaths.isEmpty else {
            throw EPUBError.emptySpine
        }

        let fallbackTitle = epubURL.deletingPathExtension().lastPathComponent
        let title = opf.title.nonEmptyTrimmed ?? fallbackTitle
        let author = opf.author.nonEmptyTrimmed ?? "Unknown Author"
        let metadata = EPUBMetadata(
            title: title,
            author: author,
            language: opf.language.nonEmptyTrimmed,
            coverPath: opf.coverPath
        )

        var chapterParagraphCounts: [Int] = []
        var firstHeadingByChapter: [Int: String] = [:]
        chapterParagraphCounts.reserveCapacity(opf.spinePaths.count)

        for (index, spinePath) in opf.spinePaths.enumerated() {
            if let data = try readEntryData(path: spinePath, in: archive) {
                let blocks = Self.extractBlocks(from: data)
                chapterParagraphCounts.append(blocks.count)
                if let heading = blocks.first(where: { $0.isHeading })?.text {
                    firstHeadingByChapter[index] = heading
                }
            } else {
                chapterParagraphCounts.append(0)
            }
        }

        let toc = buildTOC(
            from: opf,
            in: archive,
            firstHeadingByChapter: firstHeadingByChapter
        )

        return EPUBBookSummary(
            metadata: metadata,
            spinePaths: opf.spinePaths,
            toc: toc,
            chapterParagraphCounts: chapterParagraphCounts
        )
    }

    public func loadChapter(
        at epubURL: URL,
        spinePath: String,
        chapterIndex: Int,
        fallbackTitle: String
    ) throws -> ChapterContent {
        let archive = try openArchive(at: epubURL)
        guard let data = try readEntryData(path: spinePath, in: archive) else {
            throw EPUBError.missingChapter(spinePath)
        }

        let blocks = Self.extractBlocks(from: data)
        let paragraphs = blocks.enumerated().map { offset, block in
            Paragraph(
                chapterIndex: chapterIndex,
                paragraphIndex: offset,
                text: block.text,
                isHeading: block.isHeading
            )
        }

        let headingTitle = paragraphs.first(where: { $0.isHeading })?.text
        return ChapterContent(
            index: chapterIndex,
            title: headingTitle ?? fallbackTitle,
            paragraphs: paragraphs
        )
    }

    public func extractCoverData(at epubURL: URL, coverPath: String) throws -> Data? {
        let archive = try openArchive(at: epubURL)
        return try readEntryData(path: coverPath, in: archive)
    }

    // MARK: - Archive helpers

    private func openArchive(at url: URL) throws -> Archive {
        do {
            return try Archive(url: url, accessMode: .read)
        } catch {
            throw EPUBError.unreadableArchive(url.lastPathComponent)
        }
    }

    private func readEntryData(path: String, in archive: Archive) throws -> Data? {
        let normalized = Self.normalizePath(path)
        let entry = archive[normalized]
            ?? archive.first { Self.normalizePath($0.path) == normalized }
            ?? archive.first { Self.normalizePath($0.path).lowercased() == normalized.lowercased() }

        guard let entry else { return nil }
        var buffer = Data()
        buffer.reserveCapacity(Int(entry.uncompressedSize))
        _ = try archive.extract(entry) { chunk in
            buffer.append(chunk)
        }
        return buffer
    }

    private func readContainerOPFPath(from archive: Archive) throws -> String {
        guard let data = try readEntryData(path: "META-INF/container.xml", in: archive) else {
            throw EPUBError.missingContainer
        }
        let delegate = ContainerXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), let fullPath = delegate.opfPath.nonEmptyTrimmed else {
            throw EPUBError.missingContainer
        }
        return Self.normalizePath(fullPath)
    }

    // MARK: - OPF

    private struct ManifestItem {
        let id: String
        let href: String
        let mediaType: String
        let properties: Set<String>
    }

    private struct ParsedOPF {
        let title: String?
        let author: String?
        let language: String?
        let coverPath: String?
        let navPath: String?
        let ncxPath: String?
        let spinePaths: [String]
    }

    private func parseOPF(data: Data, baseDirectory: String) throws -> ParsedOPF {
        let delegate = OPFXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw EPUBError.invalidPackageDocument
        }

        let manifestByID = Dictionary(uniqueKeysWithValues: delegate.manifest.map { ($0.id, $0) })

        let spinePaths = delegate.spineIDRefs.compactMap { idRef -> String? in
            guard let item = manifestByID[idRef] else { return nil }
            return Self.resolvePath(href: item.href, baseDirectory: baseDirectory)
        }

        let navItem = delegate.manifest.first { $0.properties.contains("nav") }
        let ncxItem = delegate.manifest.first {
            $0.mediaType == "application/x-dtbncx+xml" || $0.id == delegate.spineTOCId
        }

        let coverItem: ManifestItem? =
            delegate.manifest.first(where: { $0.properties.contains("cover-image") })
            ?? delegate.coverMetaID.flatMap({ manifestByID[$0] })
            ?? delegate.manifest.first(where: {
                $0.mediaType.hasPrefix("image/") && $0.id.lowercased().contains("cover")
            })

        return ParsedOPF(
            title: delegate.title,
            author: delegate.author,
            language: delegate.language,
            coverPath: coverItem.map { Self.resolvePath(href: $0.href, baseDirectory: baseDirectory) },
            navPath: navItem.map { Self.resolvePath(href: $0.href, baseDirectory: baseDirectory) },
            ncxPath: ncxItem.map { Self.resolvePath(href: $0.href, baseDirectory: baseDirectory) },
            spinePaths: spinePaths
        )
    }

    // MARK: - TOC

    private func buildTOC(
        from opf: ParsedOPF,
        in archive: Archive,
        firstHeadingByChapter: [Int: String]
    ) -> [TOCEntry] {
        var chapterIndexByPath: [String: Int] = [:]
        for (index, path) in opf.spinePaths.enumerated() {
            chapterIndexByPath[Self.normalizePath(path)] = index
        }

        if let navPath = opf.navPath,
           let navData = try? readEntryData(path: navPath, in: archive) {
            let entries = parseNavTOC(
                data: navData,
                navBaseDirectory: parentDirectory(of: navPath),
                chapterIndexByPath: chapterIndexByPath
            )
            if !entries.isEmpty {
                return entries
            }
        }

        if let ncxPath = opf.ncxPath,
           let ncxData = try? readEntryData(path: ncxPath, in: archive) {
            let entries = parseNCXTOC(
                data: ncxData,
                ncxBaseDirectory: parentDirectory(of: ncxPath),
                chapterIndexByPath: chapterIndexByPath
            )
            if !entries.isEmpty {
                return entries
            }
        }

        return opf.spinePaths.enumerated().map { index, path in
            let fallback = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            return TOCEntry(
                id: "spine-\(index)",
                title: firstHeadingByChapter[index] ?? fallback,
                chapterIndex: index
            )
        }
    }

    private func parseNavTOC(
        data: Data,
        navBaseDirectory: String,
        chapterIndexByPath: [String: Int]
    ) -> [TOCEntry] {
        let delegate = NavXMLDelegate(
            baseDirectory: navBaseDirectory,
            chapterIndexByPath: chapterIndexByPath
        )
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return [] }
        return delegate.entries
    }

    private func parseNCXTOC(
        data: Data,
        ncxBaseDirectory: String,
        chapterIndexByPath: [String: Int]
    ) -> [TOCEntry] {
        let delegate = NCXXMLDelegate(
            baseDirectory: ncxBaseDirectory,
            chapterIndexByPath: chapterIndexByPath
        )
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return [] }
        return delegate.entries
    }

    // MARK: - XHTML block extraction

    struct RawBlock {
        let text: String
        let isHeading: Bool
    }

    static func extractBlocks(from data: Data) -> [RawBlock] {
        let delegate = XHTMLBlockDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        if parser.parse(), !delegate.blocks.isEmpty {
            return delegate.blocks
        }

        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        return extractBlocksLenient(from: html)
    }

    private static func extractBlocksLenient(from html: String) -> [RawBlock] {
        var cleaned = html
        // Remove non-body metadata and executable sections.
        for tag in ["head", "script", "style", "svg"] {
            let pattern = "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>"
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }

        // Replace <br> with newline separators before stripping remaining tags.
        cleaned = cleaned.replacingOccurrences(
            of: "(?i)<br\\s*/?>",
            with: "\n",
            options: .regularExpression
        )

        let blockPattern = "(?is)<(h[1-6]|p|blockquote|li)\\b[^>]*>(.*?)</\\1>|<(div)\\b[^>]*>((?:(?!<(?:p|h[1-6]|div|blockquote|li)\\b).)*?)</\\3>"
        guard let regex = try? NSRegularExpression(pattern: blockPattern) else {
            return []
        }

        let nsString = cleaned as NSString
        let matches = regex.matches(in: cleaned, range: NSRange(location: 0, length: nsString.length))

        var blocks: [RawBlock] = []
        for match in matches {
            let isLeafDiv = match.range(at: 3).location != NSNotFound
            let tagRange = isLeafDiv ? match.range(at: 3) : match.range(at: 1)
            let innerRange = isLeafDiv ? match.range(at: 4) : match.range(at: 2)
            let tagName = nsString.substring(with: tagRange).lowercased()
            let innerHTML = nsString.substring(with: innerRange)

            let stripped = innerHTML.replacingOccurrences(
                of: "(?s)<[^>]+>",
                with: " ",
                options: .regularExpression
            )
            let decoded = decodeHTMLEntities(stripped)
            let normalized = normalizeWhitespace(decoded)
            if !normalized.isEmpty {
                blocks.append(RawBlock(text: normalized, isHeading: tagName.hasPrefix("h")))
            }
        }

        if blocks.isEmpty {
            let stripped = cleaned.replacingOccurrences(
                of: "(?s)<[^>]+>",
                with: "\n",
                options: .regularExpression
            )
            let decoded = decodeHTMLEntities(stripped)
            for line in decoded.components(separatedBy: .newlines) {
                let normalized = normalizeWhitespace(line)
                if !normalized.isEmpty {
                    blocks.append(RawBlock(text: normalized, isHeading: false))
                }
            }
        }

        return blocks
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        let namedEntities: [String: String] = [
            "&nbsp;": " ",
            "&amp;": "&",
            "&lt;": "<",
            "&gt;": ">",
            "&quot;": "\"",
            "&apos;": "'",
            "&#39;": "'",
            "&mdash;": "—",
            "&ndash;": "–",
            "&hellip;": "…",
            "&ldquo;": "“",
            "&rdquo;": "”",
            "&lsquo;": "‘",
            "&rsquo;": "’",
        ]

        var result = text
        for (entity, replacement) in namedEntities {
            if result.contains(entity) {
                result = result.replacingOccurrences(of: entity, with: replacement)
            }
        }

        // Decode decimal numeric references: &#123;
        if let decimalRegex = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let ns = result as NSString
            let matches = decimalRegex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            var mutable = result
            for match in matches.reversed() {
                let codeString = ns.substring(with: match.range(at: 1))
                if let code = UInt32(codeString), let scalar = Unicode.Scalar(code),
                   let swiftRange = Range(match.range, in: mutable) {
                    mutable.replaceSubrange(swiftRange, with: String(scalar))
                }
            }
            result = mutable
        }

        // Decode hex numeric references: &#x1F600;
        if let hexRegex = try? NSRegularExpression(pattern: "(?i)&#x([0-9a-f]+);") {
            let ns = result as NSString
            let matches = hexRegex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            var mutable = result
            for match in matches.reversed() {
                let hexString = ns.substring(with: match.range(at: 1))
                if let code = UInt32(hexString, radix: 16), let scalar = Unicode.Scalar(code),
                   let swiftRange = Range(match.range, in: mutable) {
                    mutable.replaceSubrange(swiftRange, with: String(scalar))
                }
            }
            result = mutable
        }

        return result
    }

    static func normalizeWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpace = false

        for character in text {
            if character.isWhitespace || character == "\u{00A0}" {
                if !result.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.append(character)
            }
        }

        return result
    }

    // MARK: - Path normalization

    private func parentDirectory(of path: String) -> String {
        let normalized = Self.normalizePath(path)
        guard let slash = normalized.lastIndex(of: "/") else { return "" }
        return String(normalized[..<slash])
    }

    static func resolvePath(href: String, baseDirectory: String) -> String {
        let withoutFragment = href.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? href
        let decoded = withoutFragment.removingPercentEncoding ?? withoutFragment
        if decoded.hasPrefix("/") {
            return normalizePath(decoded)
        }
        let joined = baseDirectory.isEmpty ? decoded : "\(baseDirectory)/\(decoded)"
        return normalizePath(joined)
    }

    static func normalizePath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        let rawSegments = decoded.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
        var stack: [Substring] = []
        for segment in rawSegments {
            if segment == "." || segment.isEmpty {
                continue
            } else if segment == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                }
            } else {
                stack.append(segment)
            }
        }
        return stack.joined(separator: "/")
    }

    // MARK: - XMLParser delegates

    private final class ContainerXMLDelegate: NSObject, XMLParserDelegate {
        var opfPath: String?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            if localName(elementName) == "rootfile" {
                opfPath = attributeDict["full-path"]
            }
        }
    }

    private final class OPFXMLDelegate: NSObject, XMLParserDelegate {
        var title: String?
        var author: String?
        var language: String?
        var coverMetaID: String?
        var spineTOCId: String?
        var manifest: [ManifestItem] = []
        var spineIDRefs: [String] = []

        private var currentElement: String?
        private var currentText = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let name = localName(elementName)
            currentElement = name
            currentText = ""

            switch name {
            case "meta":
                if attributeDict["name"]?.lowercased() == "cover",
                   let content = attributeDict["content"] {
                    coverMetaID = content
                }
            case "item":
                if let id = attributeDict["id"],
                   let href = attributeDict["href"],
                   let mediaType = attributeDict["media-type"] {
                    let props = Set(
                        (attributeDict["properties"] ?? "")
                            .split(whereSeparator: \.isWhitespace)
                            .map(String.init)
                    )
                    manifest.append(ManifestItem(id: id, href: href, mediaType: mediaType, properties: props))
                }
            case "spine":
                spineTOCId = attributeDict["toc"]
            case "itemref":
                if let idRef = attributeDict["idref"] {
                    spineIDRefs.append(idRef)
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentElement == "title" || currentElement == "creator" || currentElement == "language" {
                currentText.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName)
            let value = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                switch name {
                case "title" where title == nil:
                    title = value
                case "creator" where author == nil:
                    author = value
                case "language" where language == nil:
                    language = value
                default:
                    break
                }
            }
            if currentElement == name {
                currentElement = nil
            }
        }
    }

    private final class NavXMLDelegate: NSObject, XMLParserDelegate {
        let baseDirectory: String
        let chapterIndexByPath: [String: Int]
        var entries: [TOCEntry] = []

        private var inTOCNav = false
        private var navDepth = 0
        private var currentHref: String?
        private var currentLabel = ""
        private var seenChapters: Set<Int> = []

        init(baseDirectory: String, chapterIndexByPath: [String: Int]) {
            self.baseDirectory = baseDirectory
            self.chapterIndexByPath = chapterIndexByPath
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let name = localName(elementName)
            if name == "nav" {
                let epubType = attributeDict["epub:type"] ?? attributeDict["type"] ?? ""
                if !inTOCNav && (epubType.split(whereSeparator: \.isWhitespace).contains("toc") || entries.isEmpty) {
                    inTOCNav = true
                    navDepth = 1
                } else if inTOCNav {
                    navDepth += 1
                }
            } else if inTOCNav && name == "a", let href = attributeDict["href"] {
                currentHref = href
                currentLabel = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentHref != nil {
                currentLabel.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName)
            if name == "a", let href = currentHref {
                let resolved = EPUBParser.resolvePath(href: href, baseDirectory: baseDirectory)
                let label = EPUBParser.normalizeWhitespace(currentLabel)
                if let chapterIndex = chapterIndexByPath[resolved],
                   !label.isEmpty,
                   !seenChapters.contains(chapterIndex) {
                    seenChapters.insert(chapterIndex)
                    entries.append(TOCEntry(id: "nav-\(chapterIndex)", title: label, chapterIndex: chapterIndex))
                }
                currentHref = nil
                currentLabel = ""
            } else if name == "nav" && inTOCNav {
                navDepth -= 1
                if navDepth == 0 {
                    inTOCNav = false
                }
            }
        }
    }

    private final class NCXXMLDelegate: NSObject, XMLParserDelegate {
        let baseDirectory: String
        let chapterIndexByPath: [String: Int]
        var entries: [TOCEntry] = []

        private var inNavLabelText = false
        private var currentLabel = ""
        private var currentSrc: String?
        private var seenChapters: Set<Int> = []

        init(baseDirectory: String, chapterIndexByPath: [String: Int]) {
            self.baseDirectory = baseDirectory
            self.chapterIndexByPath = chapterIndexByPath
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let name = localName(elementName)
            switch name {
            case "navpoint":
                currentLabel = ""
                currentSrc = nil
            case "text":
                inNavLabelText = true
            case "content":
                currentSrc = attributeDict["src"]
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inNavLabelText {
                currentLabel.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName)
            switch name {
            case "text":
                inNavLabelText = false
            case "navpoint":
                if let src = currentSrc {
                    let resolved = EPUBParser.resolvePath(href: src, baseDirectory: baseDirectory)
                    let label = EPUBParser.normalizeWhitespace(currentLabel)
                    if let chapterIndex = chapterIndexByPath[resolved],
                       !label.isEmpty,
                       !seenChapters.contains(chapterIndex) {
                        seenChapters.insert(chapterIndex)
                        entries.append(TOCEntry(id: "ncx-\(chapterIndex)", title: label, chapterIndex: chapterIndex))
                    }
                }
                currentLabel = ""
                currentSrc = nil
            default:
                break
            }
        }
    }

    private final class XHTMLBlockDelegate: NSObject, XMLParserDelegate {
        private static let blockTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6", "p", "blockquote", "li"]
        private static let skippedTags: Set<String> = ["head", "script", "style", "title", "svg"]

        var blocks: [RawBlock] = []
        private var skipDepth = 0
        private var inBody = false
        private var activeBlockTag: String?
        private var blockBuffer = ""
        private var divBuffer = ""
        private var divDepth = 0
        private var divHasChildBlock = false

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let name = localName(elementName)
            if Self.skippedTags.contains(name) {
                skipDepth += 1
                return
            }
            if skipDepth > 0 { return }

            if name == "body" {
                inBody = true
                return
            }
            guard inBody else { return }

            if Self.blockTags.contains(name) {
                flushDivBufferIfLeaf()
                divHasChildBlock = true
                if activeBlockTag != nil {
                    flushActiveBlock()
                }
                activeBlockTag = name
                blockBuffer = ""
            } else if name == "div" {
                divDepth += 1
                divHasChildBlock = false
                divBuffer = ""
            } else if name == "br" {
                if activeBlockTag != nil {
                    blockBuffer.append(" ")
                } else if divDepth > 0 {
                    divBuffer.append(" ")
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard skipDepth == 0, inBody else { return }
            if activeBlockTag != nil {
                blockBuffer.append(string)
            } else if divDepth > 0 {
                divBuffer.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let name = localName(elementName)
            if Self.skippedTags.contains(name), skipDepth > 0 {
                skipDepth -= 1
                return
            }
            guard skipDepth == 0 else { return }

            if name == "body" {
                flushActiveBlock()
                flushDivBufferIfLeaf()
                inBody = false
                return
            }
            guard inBody else { return }

            if name == activeBlockTag {
                flushActiveBlock()
            } else if name == "div", divDepth > 0 {
                flushDivBufferIfLeaf()
                divDepth -= 1
            }
        }

        private func flushActiveBlock() {
            guard let tag = activeBlockTag else { return }
            let normalized = EPUBParser.normalizeWhitespace(blockBuffer)
            if !normalized.isEmpty {
                blocks.append(RawBlock(text: normalized, isHeading: tag.hasPrefix("h")))
            }
            activeBlockTag = nil
            blockBuffer = ""
        }

        private func flushDivBufferIfLeaf() {
            guard !divHasChildBlock else {
                divBuffer = ""
                return
            }
            let normalized = EPUBParser.normalizeWhitespace(divBuffer)
            if !normalized.isEmpty {
                blocks.append(RawBlock(text: normalized, isHeading: false))
            }
            divBuffer = ""
        }
    }

    private static func localName(_ elementName: String) -> String {
        if let colon = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colon)...]).lowercased()
        }
        return elementName.lowercased()
    }
}

private extension Optional where Wrapped == String {
    var nonEmptyTrimmed: String? {
        guard let value = self?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}
