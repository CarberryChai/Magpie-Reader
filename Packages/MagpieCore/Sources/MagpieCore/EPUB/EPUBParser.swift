import Foundation
import ImageIO
import ZIPFoundation

public struct EPUBParser: Sendable {
    public static let defaultMaxEntryBytes: Int = 32 * 1024 * 1024
    public static let defaultMaxTotalInspectBytes: Int = 128 * 1024 * 1024
    public static let defaultMaxImagePixelDimension: Int = 2048
    public static let maxImageTotalPixels: Int = 100_000_000
    private static let maxInitialReserveCapacity: Int = 1 * 1024 * 1024

    public let maxEntryBytes: Int
    public let maxTotalInspectBytes: Int

    public init(
        maxEntryBytes: Int = EPUBParser.defaultMaxEntryBytes,
        maxTotalInspectBytes: Int = EPUBParser.defaultMaxTotalInspectBytes
    ) {
        self.maxEntryBytes = max(1, maxEntryBytes)
        self.maxTotalInspectBytes = max(1, maxTotalInspectBytes)
    }

    private struct DecompressionBudget {
        let limit: Int
        var remaining: Int

        init(limit: Int) {
            self.limit = max(1, limit)
            self.remaining = self.limit
        }
    }

    public func inspect(at epubURL: URL) throws -> EPUBBookSummary {
        try Task.checkCancellation()
        let archive = try openArchive(at: epubURL)
        var budget = DecompressionBudget(limit: maxTotalInspectBytes)

        let opfPath = try readContainerOPFPath(from: archive, budget: &budget)
        guard let opfData = try readEntryData(path: opfPath, in: archive, budget: &budget) else {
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
        var chapterBlockCounts: [Int] = []
        var firstHeadingByChapter: [Int: String] = [:]
        var validatedImages: [String: Bool] = [:]
        chapterParagraphCounts.reserveCapacity(opf.spinePaths.count)
        chapterBlockCounts.reserveCapacity(opf.spinePaths.count)

        for (index, spinePath) in opf.spinePaths.enumerated() {
            try Task.checkCancellation()
            if let data = try readEntryData(path: spinePath, in: archive, budget: &budget) {
                let blocks = Self.extractBlocks(from: data)
                let baseDirectory = parentDirectory(of: spinePath)
                var textCount = 0
                var imagePaths: [String] = []
                for block in blocks {
                    switch block {
                    case .text(let text, let isHeading):
                        textCount += 1
                        if isHeading, firstHeadingByChapter[index] == nil {
                            firstHeadingByChapter[index] = text
                        }
                    case .image(let src, _):
                        let trimmedSrc = src.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedSrc.isEmpty,
                              !trimmedSrc.lowercased().hasPrefix("data:") else {
                            continue
                        }
                        imagePaths.append(Self.resolvePath(href: trimmedSrc, baseDirectory: baseDirectory))
                    }
                }

                let readableBlockCount: Int
                if textCount > 0 {
                    readableBlockCount = textCount
                } else {
                    var validImageCount = 0
                    for archivePath in imagePaths {
                        try Task.checkCancellation()
                        if let cached = validatedImages[archivePath] {
                            if cached { validImageCount += 1 }
                            continue
                        }
                        let isValid: Bool
                        do {
                            if let imageData = try readEntryData(path: archivePath, in: archive, budget: &budget),
                               Self.imageDimensions(from: imageData) != nil {
                                isValid = true
                            } else {
                                isValid = false
                            }
                        } catch let error as CancellationError {
                            throw error
                        } catch let error as EPUBError {
                            switch error {
                            case .entryTooLarge, .archiveBudgetExceeded:
                                throw error
                            default:
                                isValid = false
                            }
                        } catch {
                            isValid = false
                        }
                        validatedImages[archivePath] = isValid
                        if isValid {
                            validImageCount += 1
                        }
                    }
                    readableBlockCount = validImageCount
                }

                chapterParagraphCounts.append(textCount)
                chapterBlockCounts.append(readableBlockCount)
            } else {
                chapterParagraphCounts.append(0)
                chapterBlockCounts.append(0)
            }
        }

        let toc = try buildTOC(
            from: opf,
            in: archive,
            firstHeadingByChapter: firstHeadingByChapter,
            budget: &budget
        )

        return EPUBBookSummary(
            metadata: metadata,
            spinePaths: opf.spinePaths,
            toc: toc,
            chapterParagraphCounts: chapterParagraphCounts,
            chapterBlockCounts: chapterBlockCounts
        )
    }

    public func loadChapter(
        at epubURL: URL,
        spinePath: String,
        chapterIndex: Int,
        fallbackTitle: String
    ) throws -> ChapterContent {
        try Task.checkCancellation()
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
            try Task.checkCancellation()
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
                } else {
                    let imageData: Data?
                    do {
                        imageData = try readEntryData(path: archivePath, in: archive)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        imageData = nil
                    }
                    if let imageData, let inspected = Self.imageDimensions(from: imageData) {
                        dims = (inspected.width, inspected.height)
                    } else {
                        dims = nil
                    }
                    validatedDimensions[archivePath] = dims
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

    public static func imageDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard !data.isEmpty,
              data.count <= defaultMaxEntryBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return imageDimensions(from: source)
    }

    private static func imageDimensions(from source: CGImageSource) -> (width: Int, height: Int)? {
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawWidth > 0,
              rawHeight > 0 else {
            return nil
        }

        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let (width, height) = (5...8).contains(orientation) ? (rawHeight, rawWidth) : (rawWidth, rawHeight)
        let (totalPixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, totalPixels <= maxImageTotalPixels else {
            return nil
        }
        return (width, height)
    }

    public static func decodeImage(
        from data: Data,
        maxPixelDimension: Int = EPUBParser.defaultMaxImagePixelDimension
    ) -> CGImage? {
        guard !data.isEmpty,
              data.count <= defaultMaxEntryBytes,
              maxPixelDimension > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let dims = imageDimensions(from: source) else {
            return nil
        }

        let targetMaxPixelSize = min(maxPixelDimension, max(dims.width, dims.height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMaxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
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

    private func findEntry(path: String, in archive: Archive) -> (entry: Entry, normalizedPath: String)? {
        let normalized = Self.normalizePath(path).precomposedStringWithCanonicalMapping
        let lowered = normalized.lowercased()
        let entry = archive[normalized]
            ?? archive.first { Self.normalizePath($0.path).precomposedStringWithCanonicalMapping == normalized }
            ?? archive.first { Self.normalizePath($0.path).precomposedStringWithCanonicalMapping.lowercased() == lowered }
        guard let entry else { return nil }
        return (entry, normalized)
    }

    private func readEntryData(path: String, in archive: Archive) throws -> Data? {
        var noBudget: DecompressionBudget?
        return try readEntryDataImpl(path: path, in: archive, budget: &noBudget)
    }

    private func readEntryData(
        path: String,
        in archive: Archive,
        budget: inout DecompressionBudget
    ) throws -> Data? {
        var optionalBudget: DecompressionBudget? = budget
        defer {
            if let updated = optionalBudget {
                budget = updated
            }
        }
        return try readEntryDataImpl(path: path, in: archive, budget: &optionalBudget)
    }

    private func readEntryDataImpl(
        path: String,
        in archive: Archive,
        budget: inout DecompressionBudget?
    ) throws -> Data? {
        try Task.checkCancellation()
        guard let found = findEntry(path: path, in: archive) else { return nil }
        let entry = found.entry
        let normalized = found.normalizedPath

        let entryLimit = maxEntryBytes
        if entry.uncompressedSize > UInt64(entryLimit) {
            throw EPUBError.entryTooLarge(path: normalized, limitBytes: entryLimit)
        }
        if let activeBudget = budget, entry.uncompressedSize > UInt64(activeBudget.remaining) {
            throw EPUBError.archiveBudgetExceeded(limitBytes: activeBudget.limit)
        }

        let safeHeaderSize = min(entry.uncompressedSize, UInt64(entryLimit))
        let reserveCount = Int(min(safeHeaderSize, UInt64(Self.maxInitialReserveCapacity)))
        var buffer = Data()
        buffer.reserveCapacity(reserveCount)

        _ = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            if chunk.count > entryLimit - buffer.count {
                throw EPUBError.entryTooLarge(path: normalized, limitBytes: entryLimit)
            }
            if let activeBudget = budget {
                if chunk.count > activeBudget.remaining {
                    throw EPUBError.archiveBudgetExceeded(limitBytes: activeBudget.limit)
                }
                budget?.remaining = activeBudget.remaining - chunk.count
            }
            buffer.append(chunk)
        }
        return buffer
    }

    private func readContainerOPFPath(
        from archive: Archive,
        budget: inout DecompressionBudget
    ) throws -> String {
        guard let data = try readEntryData(path: "META-INF/container.xml", in: archive, budget: &budget) else {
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
        firstHeadingByChapter: [Int: String],
        budget: inout DecompressionBudget
    ) throws -> [TOCEntry] {
        try Task.checkCancellation()
        var chapterIndexByPath: [String: Int] = [:]
        for (index, path) in opf.spinePaths.enumerated() {
            chapterIndexByPath[Self.normalizePath(path)] = index
        }

        if let navPath = opf.navPath {
            let navData: Data?
            do {
                navData = try readEntryData(path: navPath, in: archive, budget: &budget)
            } catch let error as CancellationError {
                throw error
            } catch let error as EPUBError {
                switch error {
                case .entryTooLarge, .archiveBudgetExceeded:
                    throw error
                default:
                    navData = nil
                }
            } catch {
                navData = nil
            }
            if let navData {
                let entries = parseNavTOC(
                    data: navData,
                    navBaseDirectory: parentDirectory(of: navPath),
                    chapterIndexByPath: chapterIndexByPath
                )
                if !entries.isEmpty {
                    return entries
                }
            }
        }

        if let ncxPath = opf.ncxPath {
            let ncxData: Data?
            do {
                ncxData = try readEntryData(path: ncxPath, in: archive, budget: &budget)
            } catch let error as CancellationError {
                throw error
            } catch let error as EPUBError {
                switch error {
                case .entryTooLarge, .archiveBudgetExceeded:
                    throw error
                default:
                    ncxData = nil
                }
            } catch {
                ncxData = nil
            }
            if let ncxData {
                let entries = parseNCXTOC(
                    data: ncxData,
                    ncxBaseDirectory: parentDirectory(of: ncxPath),
                    chapterIndexByPath: chapterIndexByPath
                )
                if !entries.isEmpty {
                    return entries
                }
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

        // 1. Detect BOM first (UTF-32 before UTF-16 because UTF-32LE shares the FF FE prefix).
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if data.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            return String(data: data.dropFirst(4), encoding: .utf32BigEndian) ?? String(decoding: data, as: UTF8.self)
        }
        if data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) {
            return String(data: data.dropFirst(4), encoding: .utf32LittleEndian) ?? String(decoding: data, as: UTF8.self)
        }
        if data.starts(with: [0xFF, 0xFE]) {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? String(decoding: data, as: UTF8.self)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? String(decoding: data, as: UTF8.self)
        }

        // 2. Detect BOM-less UTF-16LE/BE via NUL-interleaved bytes before UTF-8/ASCII probing.
        if let utf16Encoding = detectBOMlessUTF16(in: data),
           let decoded = String(data: data, encoding: utf16Encoding) {
            return decoded
        }

        // 3. Sniff declared XML/HTML charset using an ASCII-preserving ISO-Latin-1 header probe.
        if let headerPrefix = String(data: data.prefix(2048), encoding: .isoLatin1)?.lowercased(),
           let declared = sniffDeclaredEncoding(in: headerPrefix),
           let decoded = String(data: data, encoding: declared) {
            return decoded
        }

        // 4. Try UTF-8.
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        // 5. Fallback legacy encodings.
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

    private static func detectBOMlessUTF16(in data: Data) -> String.Encoding? {
        guard data.count >= 4, data.count % 2 == 0 else { return nil }
        let sampleLength = min(data.count, 512) & ~1
        let bytes = Array(data.prefix(sampleLength))

        // Skip leading UTF-16LE/BE ASCII whitespace pairs to inspect the first markup byte.
        var offset = 0
        while offset + 1 < bytes.count {
            let b0 = bytes[offset]
            let b1 = bytes[offset + 1]
            let isLEWhitespace = b1 == 0x00 && (b0 == 0x20 || b0 == 0x09 || b0 == 0x0A || b0 == 0x0D)
            let isBEWhitespace = b0 == 0x00 && (b1 == 0x20 || b1 == 0x09 || b1 == 0x0A || b1 == 0x0D)
            if isLEWhitespace || isBEWhitespace {
                offset += 2
            } else {
                break
            }
        }
        if offset + 1 < bytes.count {
            if bytes[offset] == 0x3C && bytes[offset + 1] == 0x00 {
                return .utf16LittleEndian
            }
            if bytes[offset] == 0x00 && bytes[offset + 1] == 0x3C {
                return .utf16BigEndian
            }
        }

        var evenZeros = 0
        var oddZeros = 0
        var i = 0
        while i + 1 < bytes.count {
            if bytes[i] == 0x00 && bytes[i + 1] != 0x00 {
                evenZeros += 1
            } else if bytes[i + 1] == 0x00 && bytes[i] != 0x00 {
                oddZeros += 1
            }
            i += 2
        }

        if oddZeros >= 2 && oddZeros >= evenZeros * 3 {
            return .utf16LittleEndian
        }
        if evenZeros >= 2 && evenZeros >= oddZeros * 3 {
            return .utf16BigEndian
        }
        return nil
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

    private static let namedEntityTable: [String: String] = [
        "nbsp": " ",
        "emsp": " ",
        "ensp": " ",
        "thinsp": " ",
        "amp": "&",
        "lt": "<",
        "gt": ">",
        "quot": "\"",
        "apos": "'",
        "mdash": "—",
        "ndash": "–",
        "hellip": "…",
        "ldquo": "“",
        "rdquo": "”",
        "lsquo": "‘",
        "rsquo": "’",
        "copy": "©",
        "middot": "·",
    ]

    static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }

        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        let end = text.endIndex

        while cursor < end {
            guard let ampIndex = text[cursor..<end].firstIndex(of: "&") else {
                result.append(contentsOf: text[cursor..<end])
                break
            }

            result.append(contentsOf: text[cursor..<ampIndex])
            let bodyStart = text.index(after: ampIndex)

            var scan = bodyStart
            var semiIndex: String.Index?
            var steps = 0
            while scan < end && steps < 16 {
                let ch = text[scan]
                if ch == ";" {
                    semiIndex = scan
                    break
                }
                if ch == "&" || ch == "<" || ch.isWhitespace {
                    break
                }
                scan = text.index(after: scan)
                steps += 1
            }

            if let semiIndex,
               bodyStart < semiIndex,
               let decoded = decodeEntityBody(text[bodyStart..<semiIndex]) {
                result.append(decoded)
                cursor = text.index(after: semiIndex)
            } else {
                result.append("&")
                cursor = bodyStart
            }
        }

        return result
    }

    private static func decodeEntityBody(_ body: Substring) -> String? {
        if body.hasPrefix("#") {
            let numeric = body.dropFirst()
            guard !numeric.isEmpty else { return nil }
            let codePoint: UInt32?
            if numeric.hasPrefix("x") || numeric.hasPrefix("X") {
                let hex = numeric.dropFirst()
                guard !hex.isEmpty, hex.allSatisfy(\.isHexDigit) else { return nil }
                codePoint = UInt32(hex, radix: 16)
            } else {
                guard numeric.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
                codePoint = UInt32(numeric, radix: 10)
            }
            guard let codePoint, codePoint != 0, let scalar = Unicode.Scalar(codePoint) else {
                return nil
            }
            return String(scalar)
        }

        let key = String(body)
        return namedEntityTable[key] ?? namedEntityTable[key.lowercased()]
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
