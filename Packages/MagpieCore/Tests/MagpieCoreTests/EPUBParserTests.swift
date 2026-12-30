import Foundation
import Testing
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
    }
}
