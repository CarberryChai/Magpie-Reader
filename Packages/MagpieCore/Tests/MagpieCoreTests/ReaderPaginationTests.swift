import CoreGraphics
import Foundation
import Testing
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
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
        store.flushPendingSave()

        let reloaded = ReaderAppearanceStore(storageDirectory: dir)
        #expect(reloaded.appearance.themeID == .texturedPaper)
        #expect(reloaded.appearance.fontDesign == .sans)
        #expect(reloaded.appearance.measure == .wide)
        #expect(reloaded.appearance.fontSize == ReaderAppearance.maxFontSize)
    }

    @Test func appearanceStoreDebouncesRapidUpdatesAndPersistsFinalState() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-appearance-debounce")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("reader_appearance.json")
        let store = ReaderAppearanceStore(storageDirectory: dir, saveDebounceNanoseconds: 60_000_000)
        for size in stride(from: 15.0, through: 24.0, by: 1.0) {
            store.appearance.fontSize = size
        }

        // Rapid synchronous mutations should not synchronously flush to disk on every step.
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Wait for the debounced save task to fire under parallel test execution.
        let deadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: fileURL.path) && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let reloaded = ReaderAppearanceStore(storageDirectory: dir)
        #expect(reloaded.appearance.fontSize == 24)
    }

    @Test func multiplierFormattingPreservesHundredthsAndTrimsTrailingZeros() {
        #expect(ReaderNumberFormatting.formatMultiplier(0.75, suffix: "x") == "0.75x")
        #expect(ReaderNumberFormatting.formatMultiplier(1.0, suffix: "x") == "1x")
        #expect(ReaderNumberFormatting.formatMultiplier(1.25, suffix: "x") == "1.25x")
        #expect(ReaderNumberFormatting.formatMultiplier(1.4, suffix: "×") == "1.4×")
        #expect(ReaderNumberFormatting.formatMultiplier(1.5, suffix: "x") == "1.5x")
        #expect(ReaderNumberFormatting.formatMultiplier(1.65, suffix: "×") == "1.65×")
        #expect(ReaderNumberFormatting.formatMultiplier(1.75, suffix: "x") == "1.75x")
        #expect(ReaderNumberFormatting.formatMultiplier(1.85, suffix: "×") == "1.85×")
        #expect(ReaderNumberFormatting.formatMultiplier(2.0, suffix: "×") == "2×")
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
        #expect(imagePages[0].anchor == PageAnchor(paragraphIndex: 0, charOffset: 0, imageBlockIndex: 0))
    }

    @Test func paginatorMatchesImageOnlyAndLeadingImagePageAnchors() {
        let viewport = CGSize(width: 340, height: 420)
        let img0 = ChapterImage(chapterIndex: 0, blockIndex: 0, archivePath: "OEBPS/p0.jpg", pixelWidth: 600, pixelHeight: 900)
        let img1 = ChapterImage(chapterIndex: 0, blockIndex: 1, archivePath: "OEBPS/p1.jpg", pixelWidth: 600, pixelHeight: 900)
        let twoImageChapter = ChapterContent(index: 0, title: "Gallery", paragraphs: [], blocks: [.image(img0), .image(img1)])

        let imagePages = ChapterPaginator.paginate(
            chapter: twoImageChapter,
            pageSize: viewport,
            appearance: ReaderAppearance()
        )
        #expect(imagePages.count == 2)
        if let anchor0 = imagePages[0].anchor {
            #expect(ChapterPaginator.pageIndex(in: imagePages, containing: anchor0) == 0)
        } else {
            Issue.record("Expected anchor on image page 0")
        }
        if let anchor1 = imagePages[1].anchor {
            #expect(ChapterPaginator.pageIndex(in: imagePages, containing: anchor1) == 1)
        } else {
            Issue.record("Expected anchor on image page 1")
        }
        // Generic anchor without imageBlockIndex should still land on page 0, not page 1.
        #expect(ChapterPaginator.pageIndex(in: imagePages, containing: PageAnchor(paragraphIndex: 0, charOffset: 0)) == 0)

        // Leading full-page image preceding paragraph 0 must resolve back to page 0, not paragraph 0's page.
        let p0 = Paragraph(chapterIndex: 0, paragraphIndex: 0, text: "Opening paragraph after the frontispiece illustration.", isHeading: false)
        let frontispieceChapter = ChapterContent(
            index: 0,
            title: "Frontispiece",
            paragraphs: [p0],
            blocks: [.image(img0), .paragraph(p0)]
        )
        let frontispieceViewport = CGSize(width: 340, height: 220)
        let mixedPages = ChapterPaginator.paginate(
            chapter: frontispieceChapter,
            pageSize: frontispieceViewport,
            appearance: ReaderAppearance(fontSize: 20, lineHeightMultiple: 1.7)
        )
        #expect(mixedPages.count == 2)
        if let imageAnchor = mixedPages[0].anchor {
            #expect(ChapterPaginator.pageIndex(in: mixedPages, containing: imageAnchor) == 0)
        } else {
            Issue.record("Expected anchor on frontispiece page 0")
        }
        if let textAnchor = mixedPages[1].anchor {
            #expect(ChapterPaginator.pageIndex(in: mixedPages, containing: textAnchor) == 1)
        } else {
            Issue.record("Expected anchor on text page 1")
        }
    }

    @Test func layoutMetricsParityAndPaginatedSlicesDoNotOverflowPageHeight() {
        let appearances: [ReaderAppearance] = [
            ReaderAppearance(fontSize: 14, lineHeightMultiple: 1.35, fontDesign: .serif),
            ReaderAppearance(fontSize: 18, lineHeightMultiple: 1.65, fontDesign: .serif),
            ReaderAppearance(fontSize: 24, lineHeightMultiple: 1.9, fontDesign: .sans),
            ReaderAppearance(fontSize: 28, lineHeightMultiple: 2.1, fontDesign: .sans),
        ]
        let viewports: [CGSize] = [
            CGSize(width: 320, height: 420),
            CGSize(width: 560, height: 520),
        ]

        let paragraphs = [
            Paragraph(chapterIndex: 0, paragraphIndex: 0, text: "第一章 统一排版与分页度量校验", isHeading: true),
        ] + (1...24).map { idx in
            Paragraph(
                chapterIndex: 0,
                paragraphIndex: idx,
                text: idx.isMultiple(of: 3)
                    ? "Short paragraph \(idx) to stress inter-paragraph spacing."
                    : "第 \(idx) 段混排测试：The quick brown fox jumps over the lazy dog while verifying CoreText and TextKit layout parity across multiple wrapped lines without clipping.",
                isHeading: false
            )
        }
        let chapter = ChapterContent(index: 0, title: "Parity", paragraphs: paragraphs)

        for appearance in appearances {
            let metrics = ReaderTextLayoutMetrics(appearance: appearance)
            #expect(metrics.bodyLineSpacing == CGFloat(appearance.lineSpacing))
            #expect(metrics.headingLineSpacing == CGFloat(max(4, appearance.lineSpacing * 0.8)))
            #expect(metrics.paragraphSpacing == CGFloat(appearance.paragraphSpacing))
            #expect(metrics.effectiveTextWidth(forPageWidth: 560) == 560 - metrics.textContainerHorizontalInset * 2)
            #expect(metrics.interParagraphSpacing == metrics.paragraphSpacing + metrics.textContainerVerticalInset * 2)

            for viewport in viewports {
                let pages = ChapterPaginator.paginate(
                    chapter: chapter,
                    pageSize: viewport,
                    appearance: appearance,
                    metrics: metrics
                )
                #expect(!pages.isEmpty)
                for page in pages {
                    let renderedHeight = measureRenderedPageHeight(
                        page: page,
                        pageWidth: viewport.width,
                        metrics: metrics
                    )
                    #expect(
                        renderedHeight <= viewport.height,
                        "Page \(page.pageIndex) overflowed: rendered \(renderedHeight) > viewport \(viewport.height) (fontSize=\(appearance.fontSize), design=\(appearance.fontDesign.rawValue), width=\(viewport.width))"
                    )
                }
            }
        }
    }

    private func measureRenderedPageHeight(
        page: ReaderPage,
        pageWidth: CGFloat,
        metrics: ReaderTextLayoutMetrics
    ) -> CGFloat {
        var totalHeight: CGFloat = 0
        for (index, item) in page.items.enumerated() {
            if index > 0 {
                totalHeight += metrics.paragraphSpacing
            }
            switch item {
            case .text(let slice):
                totalHeight += measureSliceHeightWithTextKit(slice: slice, pageWidth: pageWidth, metrics: metrics)
            case .image(let img):
                totalHeight += img.displayHeight
            }
        }
        return totalHeight
    }

    private func measureSliceHeightWithTextKit(
        slice: PageParagraphSlice,
        pageWidth: CGFloat,
        metrics: ReaderTextLayoutMetrics
    ) -> CGFloat {
        #if canImport(AppKit)
        let fontSize = metrics.fontSize(isHeading: slice.isHeading)
        let font: NSFont
        switch metrics.fontDesign {
        case .serif:
            let name = slice.isHeading ? "Georgia-Bold" : "Georgia"
            font = NSFont(name: name, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize, weight: slice.isHeading ? .semibold : .regular)
        case .sans:
            font = NSFont.systemFont(ofSize: fontSize, weight: slice.isHeading ? .semibold : .regular)
        }
        #elseif canImport(UIKit)
        let fontSize = metrics.fontSize(isHeading: slice.isHeading)
        let font: UIFont
        switch metrics.fontDesign {
        case .serif:
            let name = slice.isHeading ? "Georgia-Bold" : "Georgia"
            font = UIFont(name: name, size: fontSize) ?? UIFont.systemFont(ofSize: fontSize, weight: slice.isHeading ? .semibold : .regular)
        case .sans:
            font = UIFont.systemFont(ofSize: fontSize, weight: slice.isHeading ? .semibold : .regular)
        }
        #endif

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = metrics.lineSpacing(isHeading: slice.isHeading)
        paragraphStyle.lineBreakMode = .byWordWrapping

        let attributed = NSAttributedString(
            string: slice.text,
            attributes: [
                .font: font,
                .paragraphStyle: paragraphStyle,
            ]
        )
        let storage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let containerWidth = metrics.effectiveTextWidth(forPageWidth: pageWidth)
        let textContainer = NSTextContainer(size: CGSize(width: containerWidth, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        return max(20, ceil(used.height) + metrics.textContainerVerticalInset * 2)
    }
}
