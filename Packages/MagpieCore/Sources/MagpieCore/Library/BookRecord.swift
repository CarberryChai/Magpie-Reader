import Foundation

public struct ReadingPosition: Codable, Hashable, Sendable {
    public var chapterIndex: Int
    public var paragraphIndex: Int
    public var charOffset: Int

    public init(chapterIndex: Int = 0, paragraphIndex: Int = 0, charOffset: Int = 0) {
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.charOffset = charOffset
    }
}

public struct BookRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var author: String
    public var language: String?
    public var coverFilename: String?
    public var epubFilename: String
    public var spinePaths: [String]
    public var chapterParagraphCounts: [Int]
    public var toc: [TOCEntry]
    public var position: ReadingPosition
    public var progress: Double
    public var importedAt: Date
    public var lastOpenedAt: Date?

    public init(
        id: UUID = UUID(),
        title: String,
        author: String,
        language: String? = nil,
        coverFilename: String? = nil,
        epubFilename: String,
        spinePaths: [String],
        chapterParagraphCounts: [Int],
        toc: [TOCEntry],
        position: ReadingPosition = ReadingPosition(),
        progress: Double = 0,
        importedAt: Date = Date(),
        lastOpenedAt: Date? = nil
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.language = language
        self.coverFilename = coverFilename
        self.epubFilename = epubFilename
        self.spinePaths = spinePaths
        self.chapterParagraphCounts = chapterParagraphCounts
        self.toc = toc
        self.position = position
        self.progress = progress
        self.importedAt = importedAt
        self.lastOpenedAt = lastOpenedAt
    }

    public var totalChapters: Int {
        spinePaths.count
    }

    public var totalParagraphs: Int {
        chapterParagraphCounts.reduce(0, +)
    }

    public var firstReadableChapterIndex: Int {
        chapterParagraphCounts.firstIndex(where: { $0 > 0 }) ?? 0
    }

    public func nextReadableChapterIndex(after index: Int) -> Int? {
        let start = max(index + 1, 0)
        guard start < totalChapters else { return nil }
        guard chapterParagraphCounts.count == totalChapters else {
            return start
        }
        for candidate in start..<totalChapters where chapterParagraphCounts[candidate] > 0 {
            return candidate
        }
        return nil
    }

    public func previousReadableChapterIndex(before index: Int) -> Int? {
        let upper = min(index, totalChapters)
        guard upper > 0 else { return nil }
        guard chapterParagraphCounts.count == totalChapters else {
            return upper - 1
        }
        for candidate in (0..<upper).reversed() where chapterParagraphCounts[candidate] > 0 {
            return candidate
        }
        return nil
    }

    public func nearestReadableChapterIndex(from index: Int, preferForward: Bool = true) -> Int? {
        guard totalChapters > 0 else { return nil }
        let clamped = min(max(index, 0), totalChapters - 1)
        if chapterParagraphCounts.count != totalChapters || chapterParagraphCounts[clamped] > 0 {
            return clamped
        }
        if preferForward {
            return nextReadableChapterIndex(after: clamped) ?? previousReadableChapterIndex(before: clamped)
        } else {
            return previousReadableChapterIndex(before: clamped) ?? nextReadableChapterIndex(after: clamped)
        }
    }

    public func computeProgress(for position: ReadingPosition) -> Double {
        let total = totalParagraphs
        guard total > 0 else { return 0 }
        if total == 1 {
            return position.chapterIndex > 0 || position.paragraphIndex > 0 ? 1 : 0
        }

        let clampedChapter = min(max(position.chapterIndex, 0), chapterParagraphCounts.count)
        let preceding = chapterParagraphCounts.prefix(clampedChapter).reduce(0, +)
        let currentCount = clampedChapter < chapterParagraphCounts.count ? chapterParagraphCounts[clampedChapter] : 0
        let inChapter = min(max(position.paragraphIndex, 0), max(currentCount - 1, 0))
        let offset = preceding + inChapter
        return min(max(Double(offset) / Double(total - 1), 0), 1)
    }

    public func chapterTitle(at chapterIndex: Int) -> String {
        if let entry = toc.first(where: { $0.chapterIndex == chapterIndex }) {
            return entry.title
        }
        return String(localized: "Chapter \(chapterIndex + 1)", bundle: .main)
    }
}
