import Foundation
import ImageIO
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
        let author = opf.author.nonEmptyTrimmed ?? String(localized: "Unknown Author", bundle: .main)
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
                var textCount = 0
                for block in blocks {
                    if case .text(let text, let isHeading) = block {
                        textCount += 1
                        if isHeading, firstHeadingByChapter[index] == nil {
                            firstHeadingByChapter[index] = text
                        }
                    }
                }
                chapterParagraphCounts.append(textCount)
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

        let rawBlocks = Self.extractBlocks(from: data)
        let baseDirectory = parentDirectory(of: spinePath)
        var paragraphs: [Paragraph] = []
        var blocks: [ChapterBlock] = []
        var validatedDimensions: [String: (Int, Int)?] = [:]

        for rawBlock in rawBlocks {
            switch rawBlock {
            case .text(let text, let isHeading):
                let paragraph = Paragraph(
                    chapterIndex: chapterIndex,
                    paragraphIndex: paragraphs.count,
                    text: text,
                    isHeading: isHeading
                )
                paragraphs.append(paragraph)
                blocks.append(.paragraph(paragraph))

            case .image(let src, let alt):
                let trimmedSrc = src.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedSrc.isEmpty,
                      !trimmedSrc.lowercased().hasPrefix("data:") else {
                    continue
                }
                let archivePath = Self.resolvePath(href: trimmedSrc, baseDirectory: baseDirectory)
                let dims: (Int, Int)?
                if let cached = validatedDimensions[archivePath] {
                    dims = cached
                } else if let imageData = try? readEntryData(path: archivePath, in: archive),
                          let cgImage = Self.decodeImage(from: imageData) {
                    dims = (cgImage.width, cgImage.height)
                    validatedDimensions[archivePath] = dims
                } else {
                    dims = nil
                    validatedDimensions[archivePath] = nil
                }

                if let dims {
                    let image = ChapterImage(
                        chapterIndex: chapterIndex,
                        blockIndex: blocks.count,
                        archivePath: archivePath,
                        altText: alt,
                        pixelWidth: dims.0,
                        pixelHeight: dims.1
                    )
                    blocks.append(.image(image))
                }
            }
        }

        let headingTitle = paragraphs.first(where: { $0.isHeading })?.text
        return ChapterContent(
            index: chapterIndex,
            title: headingTitle ?? fallbackTitle,
            paragraphs: paragraphs,
            blocks: blocks
        )
    }

    public func extractCoverData(at epubURL: URL, coverPath: String) throws -> Data? {
        try extractResourceData(at: epubURL, resourcePath: coverPath)
    }

    public func extractResourceData(at epubURL: URL, resourcePath: String) throws -> Data? {
        let archive = try openArchive(at: epubURL)
        return try readEntryData(path: resourcePath, in: archive)
    }

    public static func decodeImage(from data: Data) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0,
              image.height > 0 else {
            return nil
        }
        return image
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
        let normalized = Self.normalizePath(path).precomposedStringWithCanonicalMapping
        let lowered = normalized.lowercased()
        let entry = archive[normalized]
            ?? archive.first { Self.normalizePath($0.path).precomposedStringWithCanonicalMapping == normalized }
            ?? archive.first { Self.normalizePath($0.path).precomposedStringWithCanonicalMapping.lowercased() == lowered }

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

        let manifestByID = Dictionary(
            delegate.manifest.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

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

    enum RawBlock: Equatable {
        case text(String, isHeading: Bool)
        case image(src: String, alt: String?)
    }

    static func extractBlocks(from data: Data) -> [RawBlock] {
        let html = decodeHTMLData(data)
        return HTMLBlockExtractor.extract(from: html)
    }

    static func decodeHTMLData(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }

        // Detect BOM before sniffing declared encoding.
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if data.starts(with: [0xFF, 0xFE]) {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? String(decoding: data, as: UTF8.self)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? String(decoding: data, as: UTF8.self)
        }

        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        // Sniff declared XML/HTML charset from the ASCII header prefix.
        let headerPrefix = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        if let declared = sniffDeclaredEncoding(in: headerPrefix),
           let decoded = String(data: data, encoding: declared) {
            return decoded
        }

        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        for fallback in [gb18030, .shiftJIS, .isoLatin1, .utf16] {
            if let decoded = String(data: data, encoding: fallback) {
                return decoded
            }
        }

        return String(decoding: data, as: UTF8.self)
    }

    private static func sniffDeclaredEncoding(in lowercaseHeader: String) -> String.Encoding? {
        let patterns = [
            "encoding\\s*=\\s*[\"']([^\"']+)[\"']",
            "charset\\s*=\\s*[\"']?([a-z0-9._-]+)",
        ]
        var charset: String?
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(
                   in: lowercaseHeader,
                   range: NSRange(location: 0, length: (lowercaseHeader as NSString).length)
               ) {
                charset = (lowercaseHeader as NSString).substring(with: match.range(at: 1))
                break
            }
        }
        guard let charset else { return nil }

        switch charset {
        case "utf-8", "utf8":
            return .utf8
        case "utf-16", "utf16":
            return .utf16
        case "utf-16le":
            return .utf16LittleEndian
        case "utf-16be":
            return .utf16BigEndian
        case "gbk", "gb2312", "gb18030", "gb_2312-80":
            return String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                )
            )
        case "big5":
            return String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.big5.rawValue)
                )
            )
        case "shift_jis", "shift-jis", "sjis", "cp932":
            return .shiftJIS
        case "euc-jp":
            return .japaneseEUC
        case "iso-8859-1", "latin1":
            return .isoLatin1
        case "windows-1252", "cp1252":
            return .windowsCP1252
        default:
            return nil
        }
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        let namedEntities: [String: String] = [
            "&nbsp;": " ",
            "&emsp;": " ",
            "&ensp;": " ",
            "&thinsp;": " ",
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
            "&copy;": "©",
            "&middot;": "·",
        ]

        var result = text
        for (entity, replacement) in namedEntities where result.contains(entity) {
            result = result.replacingOccurrences(of: entity, with: replacement)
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

    private enum HTMLBlockExtractor {
        private static let skippedTags: Set<String> = [
            "head", "script", "style", "svg", "title", "rt", "rp", "noscript",
        ]
        private static let inlineSkippedTags: Set<String> = ["rt", "rp"]
        private static let blockTags: Set<String> = [
            "h1", "h2", "h3", "h4", "h5", "h6",
            "p", "div", "blockquote", "li",
            "section", "article", "main", "pre",
            "tr", "td", "th", "dt", "dd",
            "figcaption", "header", "footer", "hr",
        ]
        private static let headingTags: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]

        static func extract(from html: String) -> [RawBlock] {
            let chars = Array(html)
            let count = chars.count
            var index = 0

            var blocks: [RawBlock] = []
            var buffer = ""
            var skipStack: [String] = []
            var headingDepth = 0
            var currentIsHeading = false

            func flushBuffer() {
                guard !buffer.isEmpty else { return }
                let decoded = EPUBParser.decodeHTMLEntities(buffer)
                let normalized = EPUBParser.normalizeWhitespace(decoded)
                if !normalized.isEmpty {
                    blocks.append(.text(normalized, isHeading: currentIsHeading))
                }
                buffer.removeAll(keepingCapacity: true)
                currentIsHeading = headingDepth > 0
            }

            while index < count {
                if chars[index] != "<" {
                    if skipStack.isEmpty {
                        buffer.append(chars[index])
                    }
                    index += 1
                    continue
                }

                // HTML comment: <!-- ... -->
                if matches(chars, at: index, literal: "<!--") {
                    index += 4
                    while index < count {
                        if matches(chars, at: index, literal: "-->") {
                            index += 3
                            break
                        }
                        index += 1
                    }
                    continue
                }

                // CDATA section: <![CDATA[ ... ]]>
                if matches(chars, at: index, literal: "<![CDATA[") {
                    index += 9
                    while index < count {
                        if matches(chars, at: index, literal: "]]>") {
                            index += 3
                            break
                        }
                        if skipStack.isEmpty {
                            buffer.append(chars[index])
                        }
                        index += 1
                    }
                    continue
                }

                // Declarations / processing instructions: <!DOCTYPE ...>, <?xml ...?>
                if index + 1 < count, chars[index + 1] == "!" || chars[index + 1] == "?" {
                    index = advancePastTagEnd(chars, from: index + 2)
                    continue
                }

                // Regular start or end tag: <tag ...> or </tag>
                var tagCursor = index + 1
                var isClosing = false
                if tagCursor < count && chars[tagCursor] == "/" {
                    isClosing = true
                    tagCursor += 1
                }
                while tagCursor < count && chars[tagCursor].isWhitespace {
                    tagCursor += 1
                }
                let nameStart = tagCursor
                while tagCursor < count && (chars[tagCursor].isLetter || chars[tagCursor].isNumber || chars[tagCursor] == ":" || chars[tagCursor] == "-" || chars[tagCursor] == "_") {
                    tagCursor += 1
                }

                if nameStart == tagCursor {
                    // Bare '<' character in prose.
                    if skipStack.isEmpty {
                        buffer.append(chars[index])
                    }
                    index += 1
                    continue
                }

                let rawName = String(chars[nameStart..<tagCursor]).lowercased()
                let tagName = EPUBParser.localName(rawName)
                let (tagEnd, isSelfClosing) = findTagEnd(chars, from: tagCursor)
                let attrEnd = max(tagCursor, isSelfClosing ? tagEnd - 2 : tagEnd - 1)
                index = tagEnd

                if skippedTags.contains(tagName) {
                    if isClosing {
                        if let matchIndex = skipStack.lastIndex(of: tagName) {
                            skipStack.removeSubrange(matchIndex...)
                        }
                    } else if !isSelfClosing {
                        if !inlineSkippedTags.contains(tagName) {
                            flushBuffer()
                        }
                        skipStack.append(tagName)
                    }
                    continue
                }

                // Extract <image href="..."> inside <svg> containers.
                if tagName == "image", !isClosing, !skipStack.isEmpty, skipStack.allSatisfy({ $0 == "svg" }) {
                    let attrs = parseAttributes(in: chars, from: tagCursor, to: attrEnd)
                    if let href = (attrs["href"] ?? attrs["xlink:href"]).nonEmptyTrimmed {
                        flushBuffer()
                        blocks.append(.image(src: href, alt: nil))
                    }
                    continue
                }

                guard skipStack.isEmpty else { continue }

                if tagName == "img", !isClosing {
                    let attrs = parseAttributes(in: chars, from: tagCursor, to: attrEnd)
                    if let src = attrs["src"].nonEmptyTrimmed {
                        flushBuffer()
                        let alt = attrs["alt"].map { EPUBParser.normalizeWhitespace($0) }.nonEmptyTrimmed
                        blocks.append(.image(src: src, alt: alt))
                    }
                    continue
                }

                if tagName == "br" {
                    if !buffer.isEmpty {
                        buffer.append(" ")
                    }
                    continue
                }

                if blockTags.contains(tagName) {
                    if headingTags.contains(tagName) {
                        if isClosing {
                            flushBuffer()
                            if headingDepth > 0 { headingDepth -= 1 }
                            currentIsHeading = headingDepth > 0
                        } else if !isSelfClosing {
                            flushBuffer()
                            headingDepth += 1
                            currentIsHeading = true
                        }
                    } else {
                        flushBuffer()
                    }
                }
            }

            flushBuffer()
            return blocks
        }

        private static func matches(_ chars: [Character], at start: Int, literal: String) -> Bool {
            let target = Array(literal)
            guard start + target.count <= chars.count else { return false }
            for offset in 0..<target.count {
                if chars[start + offset] != target[offset] {
                    return false
                }
            }
            return true
        }

        private static func advancePastTagEnd(_ chars: [Character], from start: Int) -> Int {
            var i = start
            var quote: Character?
            while i < chars.count {
                let ch = chars[i]
                if let q = quote {
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == ">" {
                    return i + 1
                }
                i += 1
            }
            return chars.count
        }

        private static func findTagEnd(_ chars: [Character], from start: Int) -> (Int, Bool) {
            var i = start
            var quote: Character?
            var lastNonSpace: Character?
            while i < chars.count {
                let ch = chars[i]
                if let q = quote {
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch
                } else if ch == ">" {
                    return (i + 1, lastNonSpace == "/")
                } else if !ch.isWhitespace {
                    lastNonSpace = ch
                }
                i += 1
            }
            return (chars.count, false)
        }

        private static func parseAttributes(in chars: [Character], from start: Int, to end: Int) -> [String: String] {
            var attrs: [String: String] = [:]
            var i = start
            let limit = min(end, chars.count)

            while i < limit {
                while i < limit && (chars[i].isWhitespace || chars[i] == "/") {
                    i += 1
                }
                let nameStart = i
                while i < limit && !chars[i].isWhitespace && chars[i] != "=" && chars[i] != "/" {
                    i += 1
                }
                guard i > nameStart else {
                    i += 1
                    continue
                }
                let name = String(chars[nameStart..<i]).lowercased()

                while i < limit && chars[i].isWhitespace {
                    i += 1
                }
                guard i < limit && chars[i] == "=" else {
                    continue
                }
                i += 1
                while i < limit && chars[i].isWhitespace {
                    i += 1
                }
                guard i < limit else { break }

                let rawValue: String
                if chars[i] == "\"" || chars[i] == "'" {
                    let quote = chars[i]
                    i += 1
                    let valStart = i
                    while i < limit && chars[i] != quote {
                        i += 1
                    }
                    rawValue = String(chars[valStart..<i])
                    if i < limit { i += 1 }
                } else {
                    let valStart = i
                    while i < limit && !chars[i].isWhitespace && chars[i] != "/" {
                        i += 1
                    }
                    rawValue = String(chars[valStart..<i])
                }

                attrs[name] = EPUBParser.decodeHTMLEntities(rawValue)
            }

            return attrs
        }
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
        private struct NavFrame {
            var label = ""
            var src: String?
            var emitted = false
        }

        let baseDirectory: String
        let chapterIndexByPath: [String: Int]
        var entries: [TOCEntry] = []

        private var inNavLabelText = false
        private var navStack: [NavFrame] = []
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
                navStack.append(NavFrame())
            case "text":
                inNavLabelText = true
            case "content":
                guard !navStack.isEmpty else { return }
                let lastIndex = navStack.count - 1
                navStack[lastIndex].src = attributeDict["src"]
                if !navStack[lastIndex].label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    emitIfReady(frame: navStack[lastIndex])
                    navStack[lastIndex].emitted = true
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inNavLabelText, !navStack.isEmpty {
                navStack[navStack.count - 1].label.append(string)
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
                guard let frame = navStack.popLast() else { return }
                if !frame.emitted {
                    emitIfReady(frame: frame)
                }
            default:
                break
            }
        }

        private func emitIfReady(frame: NavFrame) {
            guard !frame.emitted, let src = frame.src else { return }
            let resolved = EPUBParser.resolvePath(href: src, baseDirectory: baseDirectory)
            let label = EPUBParser.normalizeWhitespace(frame.label)
            if let chapterIndex = chapterIndexByPath[resolved],
               !label.isEmpty,
               !seenChapters.contains(chapterIndex) {
                seenChapters.insert(chapterIndex)
                entries.append(TOCEntry(id: "ncx-\(chapterIndex)", title: label, chapterIndex: chapterIndex))
            }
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
