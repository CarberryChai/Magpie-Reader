import Foundation

public struct ReadingPosition: Codable, Hashable, Sendable {
    public var chapterIndex: Int
    public var paragraphIndex: Int
    public var charOffset: Int
    public var imageBlockIndex: Int?

    public init(
        chapterIndex: Int = 0,
        paragraphIndex: Int = 0,
        charOffset: Int = 0,
        imageBlockIndex: Int? = nil
    ) {
        self.chapterIndex = max(0, chapterIndex)
        self.paragraphIndex = max(0, paragraphIndex)
        self.charOffset = max(0, charOffset)
        self.imageBlockIndex = imageBlockIndex.map { max(0, $0) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.chapterIndex = max(0, try container.decodeIfPresent(Int.self, forKey: .chapterIndex) ?? 0)
        self.paragraphIndex = max(0, try container.decodeIfPresent(Int.self, forKey: .paragraphIndex) ?? 0)
        self.charOffset = max(0, try container.decodeIfPresent(Int.self, forKey: .charOffset) ?? 0)
        self.imageBlockIndex = (try container.decodeIfPresent(Int.self, forKey: .imageBlockIndex)).map { max(0, $0) }
    }
}

public struct BookRecord: Identifiable, Codable, Equatable, Sendable {
    public static let defaultEstimatedParagraphLength = 250

    public let id: UUID
    public var title: String
    public var author: String
    public var language: String?
    public var coverFilename: String?
    public var epubFilename: String
    public var spinePaths: [String]
    public var chapterParagraphCounts: [Int]
    public var chapterBlockCounts: [Int]?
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
        chapterBlockCounts: [Int]? = nil,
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
        self.chapterParagraphCounts = chapterParagraphCounts.map { max(0, $0) }
        self.chapterBlockCounts = chapterBlockCounts?.map { max(0, $0) }
        self.toc = toc
        self.position = ReadingPosition()
        self.progress = progress.isFinite ? min(max(progress, 0), 1) : 0
        self.importedAt = importedAt
        self.lastOpenedAt = lastOpenedAt
        self.position = self.clampedPosition(position)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.author = try container.decode(String.self, forKey: .author)
        self.language = try container.decodeIfPresent(String.self, forKey: .language)
        self.coverFilename = try container.decodeIfPresent(String.self, forKey: .coverFilename)
        self.epubFilename = try container.decode(String.self, forKey: .epubFilename)
        self.spinePaths = try container.decode([String].self, forKey: .spinePaths)
        self.chapterParagraphCounts = (try container.decode([Int].self, forKey: .chapterParagraphCounts)).map { max(0, $0) }
        self.chapterBlockCounts = (try container.decodeIfPresent([Int].self, forKey: .chapterBlockCounts))?.map { max(0, $0) }
        self.toc = try container.decode([TOCEntry].self, forKey: .toc)
        let decodedPosition = try container.decodeIfPresent(ReadingPosition.self, forKey: .position) ?? ReadingPosition()
        let decodedProgress = try container.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        self.importedAt = try container.decode(Date.self, forKey: .importedAt)
        self.lastOpenedAt = try container.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        self.position = ReadingPosition()
        self.progress = decodedProgress.isFinite ? min(max(decodedProgress, 0), 1) : 0
        self.position = self.clampedPosition(decodedPosition)
    }

    public var totalChapters: Int {
        spinePaths.count
    }

    public var totalParagraphs: Int {
        chapterParagraphCounts.reduce(0, +)
    }

    public var effectiveChapterBlockCounts: [Int] {
        if let chapterBlockCounts, chapterBlockCounts.count == totalChapters {
            return chapterBlockCounts
        }
        return chapterParagraphCounts
    }

    private var chapterProgressCounts: [Int] {
        guard let chapterBlockCounts, chapterBlockCounts.count == chapterParagraphCounts.count else {
            return chapterParagraphCounts.map { max(0, $0) }
        }
        return zip(chapterParagraphCounts, chapterBlockCounts).map { paragraphs, blocks in
            if paragraphs > 0 {
                return paragraphs
            }
            return blocks > 0 ? 1 : 0
        }
    }

    public func clampedPosition(_ position: ReadingPosition) -> ReadingPosition {
        guard totalChapters > 0 else {
            return ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 0)
        }

        let clampedChapter = min(max(position.chapterIndex, 0), totalChapters - 1)
        let paragraphCount = clampedChapter < chapterParagraphCounts.count
            ? max(chapterParagraphCounts[clampedChapter], 0)
            : 0

        let clampedParagraph: Int
        let clampedCharOffset: Int
        if paragraphCount > 0 {
            clampedParagraph = min(max(position.paragraphIndex, 0), paragraphCount - 1)
            let sameParagraph = clampedChapter == position.chapterIndex && clampedParagraph == position.paragraphIndex
            clampedCharOffset = sameParagraph ? max(position.charOffset, 0) : 0
        } else {
            clampedParagraph = 0
            clampedCharOffset = 0
        }

        let clampedImageBlockIndex: Int?
        if clampedChapter == position.chapterIndex, let rawImageBlockIndex = position.imageBlockIndex {
            if let chapterBlockCounts, clampedChapter < chapterBlockCounts.count {
                let blockCount = max(chapterBlockCounts[clampedChapter], 0)
                clampedImageBlockIndex = blockCount > 0
                    ? min(max(rawImageBlockIndex, 0), blockCount - 1)
                    : nil
            } else {
                clampedImageBlockIndex = max(rawImageBlockIndex, 0)
            }
        } else {
            clampedImageBlockIndex = nil
        }

        return ReadingPosition(
            chapterIndex: clampedChapter,
            paragraphIndex: clampedParagraph,
            charOffset: clampedCharOffset,
            imageBlockIndex: clampedImageBlockIndex
        )
    }

    public var firstReadableChapterIndex: Int {
        effectiveChapterBlockCounts.firstIndex(where: { $0 > 0 }) ?? 0
    }

    public func nextReadableChapterIndex(after index: Int) -> Int? {
        let start = max(index + 1, 0)
        guard start < totalChapters else { return nil }
        let counts = effectiveChapterBlockCounts
        guard counts.count == totalChapters else {
            return start
        }
        for candidate in start..<totalChapters where counts[candidate] > 0 {
            return candidate
        }
        return nil
    }

    public func previousReadableChapterIndex(before index: Int) -> Int? {
        let upper = min(index, totalChapters)
        guard upper > 0 else { return nil }
        let counts = effectiveChapterBlockCounts
        guard counts.count == totalChapters else {
            return upper - 1
        }
        for candidate in (0..<upper).reversed() where counts[candidate] > 0 {
            return candidate
        }
        return nil
    }

    public func nearestReadableChapterIndex(from index: Int, preferForward: Bool = true) -> Int? {
        guard totalChapters > 0 else { return nil }
        let clamped = min(max(index, 0), totalChapters - 1)
        let counts = effectiveChapterBlockCounts
        if counts.count != totalChapters || counts[clamped] > 0 {
            return clamped
        }
        if preferForward {
            return nextReadableChapterIndex(after: clamped) ?? previousReadableChapterIndex(before: clamped)
        } else {
            return previousReadableChapterIndex(before: clamped) ?? nextReadableChapterIndex(after: clamped)
        }
    }

    public func computeProgress(
        for position: ReadingPosition,
        currentParagraphLength: Int? = nil
    ) -> Double {
        let counts = chapterProgressCounts
        let total = counts.reduce(0, +)
        guard total > 0 else { return 0 }

        let clamped = clampedPosition(position)
        let clampedChapter = min(clamped.chapterIndex, counts.count)
        let preceding = counts.prefix(clampedChapter).reduce(0, +)
        let currentCount = clampedChapter < counts.count ? counts[clampedChapter] : 0
        let inChapter = currentCount > 0 ? min(clamped.paragraphIndex, currentCount - 1) : 0
        let offset = preceding + inChapter

        if let paragraphLength = currentParagraphLength, paragraphLength > 0 {
            let fraction = min(max(Double(clamped.charOffset) / Double(paragraphLength), 0), 1)
            return min(max((Double(offset) + fraction) / Double(total), 0), 1)
        }

        let charFraction: Double
        if clamped.charOffset > 0 {
            let chars = Double(clamped.charOffset)
            charFraction = chars / (chars + Double(Self.defaultEstimatedParagraphLength))
        } else {
            charFraction = 0
        }

        if total == 1 {
            if charFraction > 0 {
                return min(max(charFraction, 0), 1)
            }
            return position.chapterIndex > 0 || position.paragraphIndex > 0 ? 1 : 0
        }

        if offset >= total - 1 {
            return 1
        }

        return min(max((Double(offset) + charFraction) / Double(total - 1), 0), 1)
    }

    public func chapterTitle(at chapterIndex: Int) -> String {
        if let entry = toc.first(where: { $0.chapterIndex == chapterIndex }) {
            return entry.title
        }
        return String(localized: "Chapter \(chapterIndex + 1)", bundle: .main)
    }
}
