import CoreGraphics
import Foundation

public struct PreloadedChapterBoundary: Equatable, Sendable {
    public let chapter: ChapterContent
    public let pages: [ReaderPage]

    public init(chapter: ChapterContent, pages: [ReaderPage]) {
        self.chapter = chapter
        self.pages = pages
    }
}

public struct ChapterBoundaryCacheKey: Equatable, Sendable {
    public let bookID: UUID
    public let chapterIndex: Int
    public let widthBucket: Int
    public let heightBucket: Int
    public let fontSize: Double
    public let lineHeightMultiple: Double
    public let fontDesign: ReaderFontDesign
    public let measure: ReaderMeasure

    public init(
        bookID: UUID,
        chapterIndex: Int,
        pageSize: CGSize,
        appearance: ReaderAppearance
    ) {
        self.bookID = bookID
        self.chapterIndex = chapterIndex
        self.widthBucket = Int((max(120, pageSize.width) / 4.0).rounded())
        self.heightBucket = Int((max(120, pageSize.height) / 4.0).rounded())
        self.fontSize = appearance.fontSize
        self.lineHeightMultiple = appearance.lineHeightMultiple
        self.fontDesign = appearance.fontDesign
        self.measure = appearance.measure
    }
}

/// Prefetches and paginates the nearest non-empty previous and next chapters
/// off the main actor so cross-chapter drags reveal real target pages immediately.
@MainActor
public final class ChapterBoundaryPreloader {
    private var currentKey: ChapterBoundaryCacheKey?
    private var previousBoundary: PreloadedChapterBoundary?
    private var nextBoundary: PreloadedChapterBoundary?
    private var prefetchTask: Task<Void, Never>?

    public init() {}

    public func boundary(for direction: PageTurnDirection) -> PreloadedChapterBoundary? {
        switch direction {
        case .backward:
            previousBoundary
        case .forward:
            nextBoundary
        }
    }

    public func update(
        key: ChapterBoundaryCacheKey,
        totalChapters: Int,
        pageSize: CGSize,
        appearance: ReaderAppearance,
        loadChapter: @escaping @Sendable (Int) async throws -> ChapterContent
    ) {
        guard currentKey != key else { return }
        prefetchTask?.cancel()
        currentKey = key
        previousBoundary = nil
        nextBoundary = nil

        guard totalChapters > 1 else { return }

        let targetKey = key
        let metrics = ReaderTextLayoutMetrics(appearance: appearance)
        let safePageSize = CGSize(width: max(120, pageSize.width), height: max(120, pageSize.height))

        prefetchTask = Task { [weak self] in
            async let prevResult = Self.loadNearestNonEmpty(
                from: targetKey.chapterIndex,
                step: -1,
                totalChapters: totalChapters,
                pageSize: safePageSize,
                appearance: appearance,
                metrics: metrics,
                loadChapter: loadChapter
            )
            async let nextResult = Self.loadNearestNonEmpty(
                from: targetKey.chapterIndex,
                step: 1,
                totalChapters: totalChapters,
                pageSize: safePageSize,
                appearance: appearance,
                metrics: metrics,
                loadChapter: loadChapter
            )

            let (prev, next) = await (prevResult, nextResult)
            guard !Task.isCancelled, let self, self.currentKey == targetKey else { return }
            self.previousBoundary = prev
            self.nextBoundary = next
        }
    }

    public func cancel() {
        prefetchTask?.cancel()
        prefetchTask = nil
        currentKey = nil
        previousBoundary = nil
        nextBoundary = nil
    }

    private nonisolated static func loadNearestNonEmpty(
        from startIndex: Int,
        step: Int,
        totalChapters: Int,
        pageSize: CGSize,
        appearance: ReaderAppearance,
        metrics: ReaderTextLayoutMetrics,
        loadChapter: @escaping @Sendable (Int) async throws -> ChapterContent
    ) async -> PreloadedChapterBoundary? {
        var cursor = startIndex + step
        while cursor >= 0 && cursor < totalChapters {
            guard !Task.isCancelled else { return nil }
            let candidateIndex = cursor
            cursor += step
            guard let chapter = try? await loadChapter(candidateIndex) else {
                continue
            }
            guard !Task.isCancelled else { return nil }
            guard !chapter.blocks.isEmpty else {
                continue
            }
            let pages = ChapterPaginator.paginate(
                chapter: chapter,
                pageSize: pageSize,
                appearance: appearance,
                metrics: metrics
            )
            guard !pages.isEmpty else {
                continue
            }
            return PreloadedChapterBoundary(chapter: chapter, pages: pages)
        }
        return nil
    }
}
