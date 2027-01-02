import CoreGraphics
import Foundation
import Testing
@testable import MagpieCore

@MainActor
struct ChapterBoundaryPreloaderTests {
    private func makeChapter(index: Int, text: String?) -> ChapterContent {
        if let text {
            let p = Paragraph(chapterIndex: index, paragraphIndex: 0, text: text, isHeading: false)
            return ChapterContent(index: index, title: "Ch \(index)", paragraphs: [p], blocks: [.paragraph(p)])
        }
        return ChapterContent(index: index, title: "Empty \(index)", paragraphs: [], blocks: [])
    }

    @Test
    func preloadsAdjacentNonEmptyChaptersSkippingEmptyOnes() async {
        let chapters: [Int: ChapterContent] = [
            0: makeChapter(index: 0, text: "Previous readable chapter text."),
            1: makeChapter(index: 1, text: nil),
            2: makeChapter(index: 2, text: "Current chapter."),
            3: makeChapter(index: 3, text: nil),
            4: makeChapter(index: 4, text: "Next readable chapter text."),
        ]

        let preloader = ChapterBoundaryPreloader()
        let key = ChapterBoundaryCacheKey(
            bookID: UUID(),
            chapterIndex: 2,
            pageSize: CGSize(width: 340, height: 640),
            appearance: ReaderAppearance()
        )
        preloader.update(
            key: key,
            totalChapters: 5,
            pageSize: CGSize(width: 340, height: 640),
            appearance: ReaderAppearance()
        ) { index in
            chapters[index]!
        }

        // Wait briefly for the detached async preload to complete.
        for _ in 0..<50 {
            if preloader.boundary(for: .backward) != nil && preloader.boundary(for: .forward) != nil {
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        #expect(preloader.boundary(for: .backward)?.chapter.index == 0)
        #expect(preloader.boundary(for: .backward)?.pages.isEmpty == false)
        #expect(preloader.boundary(for: .forward)?.chapter.index == 4)
        #expect(preloader.boundary(for: .forward)?.pages.isEmpty == false)

        // Changing font size invalidates stale boundaries immediately.
        var larger = ReaderAppearance()
        larger.fontSize = 26
        let newKey = ChapterBoundaryCacheKey(
            bookID: key.bookID,
            chapterIndex: 2,
            pageSize: CGSize(width: 340, height: 640),
            appearance: larger
        )
        preloader.update(
            key: newKey,
            totalChapters: 5,
            pageSize: CGSize(width: 340, height: 640),
            appearance: larger
        ) { index in
            try? await Task.sleep(nanoseconds: 40_000_000)
            return chapters[index]!
        }
        #expect(preloader.boundary(for: .forward) == nil)
        preloader.cancel()
    }
}
