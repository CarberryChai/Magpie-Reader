import CoreGraphics
import Foundation
import Testing
@testable import MagpieCore

@Suite("ReaderAppearance & ChapterPaginator")
@MainActor
struct ReaderPaginationTests {
    @Test func appearanceStorePersistsAndClampsPreferences() throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-appearance")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ReaderAppearanceStore(storageDirectory: dir)
        #expect(store.appearance.themeID == .warmSepia)
        #expect(store.appearance.fontSize == 18)

        store.appearance = ReaderAppearance(
            fontSize: 40,
            lineHeightMultiple: 0.9,
            themeID: .texturedPaper,
            fontDesign: .sans,
            measure: .wide
        )
        #expect(store.appearance.fontSize == ReaderAppearance.maxFontSize)
        #expect(store.appearance.lineHeightMultiple == ReaderAppearance.minLineHeightMultiple)

        let reloaded = ReaderAppearanceStore(storageDirectory: dir)
        #expect(reloaded.appearance.themeID == .texturedPaper)
        #expect(reloaded.appearance.fontDesign == .sans)
        #expect(reloaded.appearance.measure == .wide)
        #expect(reloaded.appearance.fontSize == ReaderAppearance.maxFontSize)
    }

    @Test func paginatorPreservesFullTextAcrossPagesAndAnchorsOnReflow() {
        let paragraphs = [
            Paragraph(chapterIndex: 0, paragraphIndex: 0, text: "第一章 长夜灯火", isHeading: true),
        ] + (1...18).map { index in
            Paragraph(
                chapterIndex: 0,
                paragraphIndex: index,
                text: "这是第 \(index) 段中文测试内容，混排 English prose so pagination splits cleanly across pages with exact offsets.",
                isHeading: false
            )
        }
        let chapter = ChapterContent(index: 0, title: "第一章", paragraphs: paragraphs)

        let compactAppearance = ReaderAppearance(fontSize: 16, lineHeightMultiple: 1.5)
        let largeAppearance = ReaderAppearance(fontSize: 24, lineHeightMultiple: 1.9)
        let viewport = CGSize(width: 340, height: 420)

        let compactPages = ChapterPaginator.paginate(chapter: chapter, pageSize: viewport, appearance: compactAppearance)
        let largePages = ChapterPaginator.paginate(chapter: chapter, pageSize: viewport, appearance: largeAppearance)

        #expect(compactPages.count > 1)
        #expect(largePages.count > compactPages.count)

        // Reconstructing every paragraph from compactPages must match original text exactly.
        for paragraph in paragraphs {
            let matchingSlices = compactPages
                .flatMap(\.slices)
                .filter { $0.paragraphIndex == paragraph.paragraphIndex }
            #expect(!matchingSlices.isEmpty)
            let combined = matchingSlices.map(\.text).joined()
            #expect(combined == paragraph.text)

            for slice in matchingSlices {
                let start = paragraph.text.index(paragraph.text.startIndex, offsetBy: slice.charRange.lowerBound)
                let end = paragraph.text.index(paragraph.text.startIndex, offsetBy: slice.charRange.upperBound)
                #expect(String(paragraph.text[start..<end]) == slice.text)
            }
        }

        // Reflow anchor lookup must land on the page containing paragraph 10.
        let anchor = PageAnchor(paragraphIndex: 10, charOffset: 0)
        let targetPageIndex = ChapterPaginator.pageIndex(in: largePages, containing: anchor)
        #expect(largePages[targetPageIndex].slices.contains { $0.paragraphIndex == 10 })
    }

    @Test func paginatorTerminatesOnTinyViewport() {
        let chapter = ChapterContent(
            index: 0,
            title: "Tiny",
            paragraphs: [
                Paragraph(chapterIndex: 0, paragraphIndex: 0, text: "A very long line for a tiny viewport test.", isHeading: false),
            ]
        )
        let pages = ChapterPaginator.paginate(
            chapter: chapter,
            pageSize: CGSize(width: 120, height: 80),
            appearance: ReaderAppearance(fontSize: 24, lineHeightMultiple: 2.0)
        )
        #expect(!pages.isEmpty)
        let reconstructed = pages.flatMap(\.slices).map(\.text).joined()
        #expect(reconstructed == chapter.paragraphs[0].text)
    }

    @Test func paginatorHandlesMixedTextAndImagesAndImageOnlyChapters() {
        let p0 = Paragraph(chapterIndex: 0, paragraphIndex: 0, text: "Chapter Heading", isHeading: true)
        let p1 = Paragraph(chapterIndex: 0, paragraphIndex: 1, text: "First paragraph before the illustration.", isHeading: false)
        let img = ChapterImage(chapterIndex: 0, blockIndex: 2, archivePath: "OEBPS/fig1.jpg", altText: "Figure 1", pixelWidth: 600, pixelHeight: 400)
        let p2 = Paragraph(chapterIndex: 0, paragraphIndex: 2, text: "Paragraph after the illustration with enough text to verify full reconstruction.", isHeading: false)

        let mixedChapter = ChapterContent(
            index: 0,
            title: "Mixed",
            paragraphs: [p0, p1, p2],
            blocks: [.paragraph(p0), .paragraph(p1), .image(img), .paragraph(p2)]
        )
        let viewport = CGSize(width: 340, height: 420)
        let pages = ChapterPaginator.paginate(
            chapter: mixedChapter,
            pageSize: viewport,
            appearance: ReaderAppearance(fontSize: 18, lineHeightMultiple: 1.6)
        )

        #expect(!pages.isEmpty)
        let imageItems = pages.flatMap(\.items).compactMap { item -> PageImageSlice? in
            if case .image(let slice) = item { return slice }
            return nil
        }
        #expect(imageItems.count == 1)
        #expect(imageItems[0].archivePath == "OEBPS/fig1.jpg")
        #expect(imageItems[0].displayWidth <= viewport.width)
        #expect(imageItems[0].displayHeight <= viewport.height * 0.90)

        for paragraph in [p0, p1, p2] {
            let text = pages.flatMap(\.slices).filter { $0.paragraphIndex == paragraph.paragraphIndex }.map(\.text).joined()
            #expect(text == paragraph.text)
        }

        let onlyImg = ChapterImage(chapterIndex: 1, blockIndex: 0, archivePath: "OEBPS/title.jpg", pixelWidth: 600, pixelHeight: 900)
        let imageOnlyChapter = ChapterContent(index: 1, title: "Title", paragraphs: [], blocks: [.image(onlyImg)])
        let imagePages = ChapterPaginator.paginate(
            chapter: imageOnlyChapter,
            pageSize: viewport,
            appearance: ReaderAppearance()
        )
        #expect(imagePages.count == 1)
        #expect(imagePages[0].items.count == 1)
        #expect(imagePages[0].anchor == PageAnchor(paragraphIndex: 0, charOffset: 0))
    }
}
