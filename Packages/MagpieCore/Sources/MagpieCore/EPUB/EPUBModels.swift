import Foundation

public struct TOCEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let chapterIndex: Int

    public init(id: String, title: String, chapterIndex: Int) {
        self.id = id
        self.title = title
        self.chapterIndex = chapterIndex
    }
}

public struct Paragraph: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterIndex: Int
    public let paragraphIndex: Int
    public let text: String
    public let isHeading: Bool

    public init(chapterIndex: Int, paragraphIndex: Int, text: String, isHeading: Bool) {
        self.id = "\(chapterIndex):\(paragraphIndex)"
        self.chapterIndex = chapterIndex
        self.paragraphIndex = paragraphIndex
        self.text = text
        self.isHeading = isHeading
    }
}

public struct ChapterImage: Identifiable, Equatable, Sendable {
    public let id: String
    public let chapterIndex: Int
    public let blockIndex: Int
    public let archivePath: String
    public let altText: String?
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(
        chapterIndex: Int,
        blockIndex: Int,
        archivePath: String,
        altText: String? = nil,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        self.id = "\(chapterIndex):img:\(blockIndex)"
        self.chapterIndex = chapterIndex
        self.blockIndex = blockIndex
        self.archivePath = archivePath
        self.altText = altText
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public var aspectRatio: Double {
        guard pixelWidth > 0, pixelHeight > 0 else { return 1.0 }
        return Double(pixelWidth) / Double(pixelHeight)
    }
}

public enum ChapterBlock: Identifiable, Equatable, Sendable {
    case paragraph(Paragraph)
    case image(ChapterImage)

    public var id: String {
        switch self {
        case .paragraph(let paragraph):
            paragraph.id
        case .image(let image):
            image.id
        }
    }
}

public struct ChapterContent: Equatable, Sendable {
    public let index: Int
    public let title: String
    public let paragraphs: [Paragraph]
    public let blocks: [ChapterBlock]

    public init(
        index: Int,
        title: String,
        paragraphs: [Paragraph],
        blocks: [ChapterBlock]? = nil
    ) {
        self.index = index
        self.title = title
        self.paragraphs = paragraphs
        self.blocks = blocks ?? paragraphs.map { .paragraph($0) }
    }

    public var isEmpty: Bool {
        blocks.isEmpty
    }
}

public struct EPUBMetadata: Equatable, Sendable {
    public let title: String
    public let author: String
    public let language: String?
    public let coverPath: String?

    public init(title: String, author: String, language: String?, coverPath: String?) {
        self.title = title
        self.author = author
        self.language = language
        self.coverPath = coverPath
    }
}

public struct EPUBBookSummary: Equatable, Sendable {
    public let metadata: EPUBMetadata
    public let spinePaths: [String]
    public let toc: [TOCEntry]
    public let chapterParagraphCounts: [Int]
    public let chapterBlockCounts: [Int]

    public init(
        metadata: EPUBMetadata,
        spinePaths: [String],
        toc: [TOCEntry],
        chapterParagraphCounts: [Int],
        chapterBlockCounts: [Int]? = nil
    ) {
        self.metadata = metadata
        self.spinePaths = spinePaths
        self.toc = toc
        self.chapterParagraphCounts = chapterParagraphCounts
        self.chapterBlockCounts = chapterBlockCounts ?? chapterParagraphCounts
    }
}

public enum EPUBError: Error, LocalizedError, Equatable, Sendable {
    case unreadableArchive(String)
    case missingContainer
    case missingPackageDocument(String)
    case invalidPackageDocument
    case emptySpine
    case missingChapter(String)
    case entryTooLarge(path: String, limitBytes: Int)
    case archiveBudgetExceeded(limitBytes: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableArchive(let path):
            String(localized: "Cannot open EPUB archive at \(path).", bundle: .main)
        case .missingContainer:
            String(localized: "Missing META-INF/container.xml in EPUB.", bundle: .main)
        case .missingPackageDocument(let path):
            String(localized: "Missing package document at \(path).", bundle: .main)
        case .invalidPackageDocument:
            String(localized: "Cannot parse EPUB package document.", bundle: .main)
        case .emptySpine:
            String(localized: "EPUB contains no readable chapters.", bundle: .main)
        case .missingChapter(let path):
            String(localized: "Missing chapter entry at \(path).", bundle: .main)
        case .entryTooLarge(let path, let limitBytes):
            String(localized: "EPUB entry \(path) exceeds the maximum allowed size of \(limitBytes) bytes.", bundle: .main)
        case .archiveBudgetExceeded(let limitBytes):
            String(localized: "EPUB total decompressed size exceeds the maximum allowed budget of \(limitBytes) bytes.", bundle: .main)
        }
    }
}
