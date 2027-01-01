import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import ZIPFoundation
@testable import MagpieCore

@Suite("EPUBParser")
struct EPUBParserTests {
    @Test func inspectsValidEPUB3AndLoadsChapters() throws {
        let dir = try TestEPUBFactory.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let parser = EPUBParser()

        let summary = try parser.inspect(at: epubURL)
        #expect(summary.metadata.title == "Magpie Tales")
        #expect(summary.metadata.author == "Ada Reader")
        #expect(summary.metadata.language == "zh-CN")
        #expect(summary.metadata.coverPath == "OEBPS/images/cover.png")
        #expect(summary.spinePaths == ["OEBPS/text/ch1.xhtml", "OEBPS/text/ch2.xhtml"])
        #expect(summary.toc.map(\.title) == ["第一章 清晨", "Chapter Two"])
        #expect(summary.chapterParagraphCounts == [3, 2])

        let coverData = try parser.extractCoverData(at: epubURL, coverPath: try #require(summary.metadata.coverPath))
        #expect(coverData == TestEPUBFactory.minimalPNG)

        let chapter1 = try parser.loadChapter(
            at: epubURL,
            spinePath: summary.spinePaths[0],
            chapterIndex: 0,
            fallbackTitle: "Fallback"
        )
        #expect(chapter1.title == "第一章 清晨")
        #expect(chapter1.paragraphs.count == 3)
        #expect(chapter1.paragraphs[0].isHeading == true)
        #expect(chapter1.paragraphs[1].text == "阳光照进房间。窗外的喜鹊叫了两声！")
        #expect(chapter1.paragraphs[2].text == "She opened the book and started reading.")
    }

    @Test func fallsBackCleanlyForEPUB2NCXAndMalformedXHTML() throws {
        let dir = try TestEPUBFactory.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeMalformedEPUB2(in: dir)
        let parser = EPUBParser()

        let summary = try parser.inspect(at: epubURL)
        #expect(summary.metadata.title == "Legacy Book")
        #expect(summary.metadata.author == "Legacy Author")
        #expect(summary.metadata.coverPath == "cover.png")
        #expect(summary.toc.map(\.title) == ["Old Chapter 1"])

        let chapter = try parser.loadChapter(
            at: epubURL,
            spinePath: summary.spinePaths[0],
            chapterIndex: 0,
            fallbackTitle: "Fallback"
        )
        #expect(chapter.paragraphs.count == 3)
        #expect(chapter.paragraphs[0].text == "Heading One")
        #expect(chapter.paragraphs[0].isHeading == true)
        #expect(chapter.paragraphs[1].text == "First line after break & entity.")
        #expect(chapter.paragraphs[2].text == "Nested paragraph “quoted”.")
    }

    @Test func extractsDirectBodySectionRubyUnclosedPAndGB18030AndHandlesDuplicateManifestIDs() throws {
        let dir = try TestEPUBFactory.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeCoverFirstAndEdgeCaseEPUB(in: dir)
        let parser = EPUBParser()

        let summary = try parser.inspect(at: epubURL)
        #expect(summary.metadata.title == "Edge Case Book")
        #expect(summary.chapterParagraphCounts[0] == 0)
        #expect(summary.chapterParagraphCounts[1] >= 4)
        #expect(summary.chapterParagraphCounts[2] == 1)

        let ch1 = try parser.loadChapter(
            at: epubURL,
            spinePath: summary.spinePaths[1],
            chapterIndex: 1,
            fallbackTitle: "Ch1"
        )
        let ch1Texts = ch1.paragraphs.map(\.text)
        #expect(ch1Texts.contains("Direct body prose before section."))
        #expect(ch1Texts.contains("Section text with 汉字."))
        #expect(ch1Texts.contains("Unclosed paragraph one"))
        #expect(ch1Texts.contains("Unclosed paragraph two"))
        #expect(ch1Texts.contains("Table cell text"))

        let ch2 = try parser.loadChapter(
            at: epubURL,
            spinePath: summary.spinePaths[2],
            chapterIndex: 2,
            fallbackTitle: "Ch2"
        )
        #expect(ch2.paragraphs.map(\.text) == ["这是中文编码测试。"])
    }

    @Test func preservesNestedNCXNavPointsInOrder() throws {
        let dir = try TestEPUBFactory.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeNestedNCXEPUB2(in: dir)
        let summary = try EPUBParser().inspect(at: epubURL)

        #expect(summary.toc.map(\.title) == ["Part I", "Chapter 1", "Chapter 2"])
        #expect(summary.toc.map(\.chapterIndex) == [0, 1, 2])
    }

    @Test func extractsValidInlineAndSVGImagesAndDropsCorruptedImages() throws {
        let dir = try TestEPUBFactory.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeInlineAndSVGImageEPUB(in: dir)
        let parser = EPUBParser()
        let summary = try parser.inspect(at: epubURL)
        #expect(summary.chapterParagraphCounts == [0, 3])

        let svgChapter = try parser.loadChapter(
            at: epubURL,
            spinePath: summary.spinePaths[0],
            chapterIndex: 0,
            fallbackTitle: "SVG"
        )
        #expect(svgChapter.paragraphs.isEmpty)
        #expect(svgChapter.blocks.count == 1)
        if case .image(let img) = svgChapter.blocks[0] {
            #expect(img.archivePath == "OEBPS/images/good.png")
            #expect(img.pixelWidth == 1)
            #expect(img.pixelHeight == 1)
        } else {
            Issue.record("Expected SVG image block")
        }

        let mixed = try parser.loadChapter(
            at: epubURL,
            spinePath: summary.spinePaths[1],
            chapterIndex: 1,
            fallbackTitle: "Mixed"
        )
        #expect(mixed.paragraphs.map(\.text) == ["Title", "Before image.", "After image."])
        #expect(mixed.paragraphs.map(\.paragraphIndex) == [0, 1, 2])
        #expect(mixed.blocks.count == 4)

        if case .image(let inlineImg) = mixed.blocks[2] {
            #expect(inlineImg.archivePath == "OEBPS/images/good.png")
            #expect(inlineImg.altText == "Sample diagram")
        } else {
            Issue.record("Expected valid inline image at block index 2")
        }
        #expect(summary.chapterBlockCounts == [1, 3])
    }

    @Test func rejectsOversizedDecompressedEntryAndTotalInspectBudget() throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-zip-bomb")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Highly compressible payload (256 KB of repeated 'a' deflates to < 1 KB).
        let bigBody = "<p>" + String(repeating: "a", count: 256 * 1024) + "</p>"
        let singleBombURL = try Self.makeCustomEPUB(
            in: dir,
            filename: "bomb.epub",
            chapters: [("ch1.xhtml", Data("<html><body>\(bigBody)</body></html>".utf8))]
        )

        let tightEntryParser = EPUBParser(maxEntryBytes: 32 * 1024, maxTotalInspectBytes: 128 * 1024)
        #expect(throws: EPUBError.entryTooLarge(path: "OEBPS/ch1.xhtml", limitBytes: 32 * 1024)) {
            try tightEntryParser.inspect(at: singleBombURL)
        }

        // Three 20 KB chapters pass per-entry limit (32 KB) but exceed total inspect budget (48 KB).
        let mediumBody = "<p>" + String(repeating: "b", count: 20 * 1024) + "</p>"
        let budgetURL = try Self.makeCustomEPUB(
            in: dir,
            filename: "budget.epub",
            chapters: [
                ("ch1.xhtml", Data("<html><body>\(mediumBody)</body></html>".utf8)),
                ("ch2.xhtml", Data("<html><body>\(mediumBody)</body></html>".utf8)),
                ("ch3.xhtml", Data("<html><body>\(mediumBody)</body></html>".utf8)),
            ]
        )

        let tightBudgetParser = EPUBParser(maxEntryBytes: 32 * 1024, maxTotalInspectBytes: 48 * 1024)
        #expect(throws: EPUBError.archiveBudgetExceeded(limitBytes: 48 * 1024)) {
            try tightBudgetParser.inspect(at: budgetURL)
        }
    }

    @Test func rejectsSpoofedHugeUncompressedSizeHeaderWithoutAllocating() throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-spoof-zip")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeSampleEPUB3(in: dir, filename: "spoofed.epub")
        var raw = try Data(contentsOf: epubURL)

        // Patch uncompressedSize (4-byte LE) in both local header and central directory for OEBPS/text/ch1.xhtml
        // to 0xFFFF_FFFF (~4 GB) so default EPUBParser rejects it before any Int allocation.
        let targetName = Data("OEBPS/text/ch1.xhtml".utf8)
        let localSig = Data([0x50, 0x4B, 0x03, 0x04])
        let cdSig = Data([0x50, 0x4B, 0x01, 0x02])

        var patchedCount = 0
        var searchStart = raw.startIndex
        while let nameRange = raw.range(of: targetName, in: searchStart..<raw.endIndex) {
            // Local file header: filename starts 30 bytes after signature, uncompressed size is at +22.
            if nameRange.lowerBound >= 30,
               raw[(nameRange.lowerBound - 30)..<(nameRange.lowerBound - 26)] == localSig {
                let sizeOffset = nameRange.lowerBound - 30 + 22
                raw.replaceSubrange(sizeOffset..<(sizeOffset + 4), with: [0xFF, 0xFF, 0xFF, 0xFF])
                patchedCount += 1
            }
            // Central directory header: filename starts 46 bytes after signature, uncompressed size is at +24.
            if nameRange.lowerBound >= 46,
               raw[(nameRange.lowerBound - 46)..<(nameRange.lowerBound - 42)] == cdSig {
                let sizeOffset = nameRange.lowerBound - 46 + 24
                raw.replaceSubrange(sizeOffset..<(sizeOffset + 4), with: [0xFF, 0xFF, 0xFF, 0xFF])
                patchedCount += 1
            }
            searchStart = nameRange.upperBound
        }
        #expect(patchedCount == 2)
        try raw.write(to: epubURL)

        let parser = EPUBParser()
        #expect(throws: EPUBError.entryTooLarge(path: "OEBPS/text/ch1.xhtml", limitBytes: EPUBParser.defaultMaxEntryBytes)) {
            try parser.inspect(at: epubURL)
        }
    }

    @Test func respectsTaskCancellationDuringInspect() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubURL = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try EPUBParser().inspect(at: epubURL)
        }

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func decodesHTMLEntitiesInSinglePassWithoutDoubleDecoding() {
        #expect(EPUBParser.decodeHTMLEntities("&amp;#65;") == "&#65;")
        #expect(EPUBParser.decodeHTMLEntities("&amp;lt;") == "&lt;")
        #expect(EPUBParser.decodeHTMLEntities("&amp;amp;") == "&amp;")
        #expect(EPUBParser.decodeHTMLEntities("&#65; &#x42; &#X43; &#x1F600;") == "A B C 😀")
        #expect(EPUBParser.decodeHTMLEntities("Tom & Jerry &amp; Co.") == "Tom & Jerry & Co.")
        #expect(EPUBParser.decodeHTMLEntities("&&amp;&unknown;") == "&&&unknown;")
        #expect(EPUBParser.decodeHTMLEntities("&ldquo;Hi&rdquo; &mdash; &apos;ok&apos; &#39;x&#39;") == "“Hi” — 'ok' 'x'")
    }

    @Test func decodesBOMlessUTF16AndDeclaredEncodingsInCorrectOrder() throws {
        let sampleHTML = "<html><body><p>Hello 世界 &amp; friends</p></body></html>"

        let utf16LEData = try #require(sampleHTML.data(using: .utf16LittleEndian))
        #expect(EPUBParser.decodeHTMLData(utf16LEData) == sampleHTML)

        let utf16BEData = try #require(sampleHTML.data(using: .utf16BigEndian))
        #expect(EPUBParser.decodeHTMLData(utf16BEData) == sampleHTML)

        let utf16LEWithBOM = Data([0xFF, 0xFE]) + utf16LEData
        #expect(EPUBParser.decodeHTMLData(utf16LEWithBOM) == sampleHTML)

        let latin1HTML = "<html><head><meta charset=\"iso-8859-1\"/></head><body><p>Caf\u{00E9}</p></body></html>"
        let latin1Data = try #require(latin1HTML.data(using: .isoLatin1))
        #expect(EPUBParser.decodeHTMLData(latin1Data) == latin1HTML)
    }

    @Test func inspectsImageDimensionsWithoutFullDecodeAndDownsamplesDisplayImages() throws {
        let pngData = try Self.makeSolidPNG(width: 1200, height: 800)

        let dims = try #require(EPUBParser.imageDimensions(from: pngData))
        #expect(dims.width == 1200)
        #expect(dims.height == 800)

        let downsampled = try #require(EPUBParser.decodeImage(from: pngData, maxPixelDimension: 256))
        #expect(max(downsampled.width, downsampled.height) == 256)
        #expect(downsampled.width == 256)
        #expect(downsampled.height <= 172 && downsampled.height >= 170)

        // Small image is not upscaled.
        let tiny = try #require(EPUBParser.decodeImage(from: TestEPUBFactory.minimalPNG, maxPixelDimension: 256))
        #expect(tiny.width == 1)
        #expect(tiny.height == 1)

        // Pixel-bomb dimensions in PNG IHDR (20000 x 20000 = 400M pixels > 100M cap) are rejected without decoding.
        var bombPNG = TestEPUBFactory.minimalPNG
        // PNG IHDR width is bytes 16..<20, height is bytes 20..<24 (big-endian UInt32).
        let hugeDim: UInt32 = 20_000
        var be = hugeDim.bigEndian
        let dimBytes = withUnsafeBytes(of: &be) { Data($0) }
        bombPNG.replaceSubrange(16..<20, with: dimBytes)
        bombPNG.replaceSubrange(20..<24, with: dimBytes)
        #expect(EPUBParser.imageDimensions(from: bombPNG) == nil)
        #expect(EPUBParser.decodeImage(from: bombPNG) == nil)
    }

    // MARK: - Helpers

    private static func makeCustomEPUB(
        in directory: URL,
        filename: String,
        chapters: [(String, Data)]
    ) throws -> URL {
        let url = directory.appendingPathComponent(filename)
        let manifestItems = chapters.enumerated().map { idx, item in
            "<item id=\"c\(idx)\" href=\"\(item.0)\" media-type=\"application/xhtml+xml\"/>"
        }.joined(separator: "\n")
        let spineItems = chapters.indices.map { idx in
            "<itemref idref=\"c\(idx)\"/>"
        }.joined(separator: "\n")

        let archive = try Archive(url: url, accessMode: .create)
        let baseEntries: [(String, Data, CompressionMethod)] = [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Custom Book</dc:title>
                    <dc:creator>Test</dc:creator>
                  </metadata>
                  <manifest>
                    \(manifestItems)
                  </manifest>
                  <spine>
                    \(spineItems)
                  </spine>
                </package>
                """.utf8), .deflate),
        ] + chapters.map { ("OEBPS/\($0.0)", $0.1, .deflate) }

        for (path, data, method) in baseEntries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: method
            ) { position, size in
                let start = Int(position)
                let end = min(start + size, data.count)
                return data.subdata(in: start..<end)
            }
        }
        return url
    }

    private static func makeSolidPNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw EPUBError.invalidPackageDocument
        }
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = ctx.makeImage() else {
            throw EPUBError.invalidPackageDocument
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw EPUBError.invalidPackageDocument
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw EPUBError.invalidPackageDocument
        }
        return mutableData as Data
    }
}
