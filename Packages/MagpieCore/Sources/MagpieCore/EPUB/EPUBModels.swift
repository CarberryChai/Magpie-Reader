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

public struct ChapterContent: Equatable, Sendable {
    public let index: Int
    public let title: String
    public let paragraphs: [Paragraph]

    public init(index: Int, title: String, paragraphs: [Paragraph]) {
        self.index = index
        self.title = title
        self.paragraphs = paragraphs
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

    public init(
        metadata: EPUBMetadata,
        spinePaths: [String],
        toc: [TOCEntry],
        chapterParagraphCounts: [Int]
    ) {
        self.metadata = metadata
        self.spinePaths = spinePaths
        self.toc = toc
        self.chapterParagraphCounts = chapterParagraphCounts
    }
}

public enum EPUBError: Error, LocalizedError, Equatable, Sendable {
    case unreadableArchive(String)
    case missingContainer
    case missingPackageDocument(String)
    case invalidPackageDocument
    case emptySpine
    case missingChapter(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableArchive(let path):
            "Cannot open EPUB archive at \(path)."
        case .missingContainer:
            "Missing META-INF/container.xml in EPUB."
        case .missingPackageDocument(let path):
            "Missing package document at \(path)."
        case .invalidPackageDocument:
            "Cannot parse EPUB package document."
        case .emptySpine:
            "EPUB contains no readable chapters."
        case .missingChapter(let path):
            "Missing chapter entry at \(path)."
        }
    }
}
