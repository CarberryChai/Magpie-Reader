import CoreGraphics
import Foundation
import Observation

public enum LibraryError: Error, LocalizedError, Sendable {
    case bookNotFound(UUID)
    case chapterOutOfRange(Int)
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .bookNotFound:
            String(localized: "The selected book could not be found in the library.", bundle: .main)
        case .chapterOutOfRange(let index):
            String(localized: "Chapter \(index + 1) does not exist in this book.", bundle: .main)
        case .persistenceFailed(let reason):
            String(localized: "Failed to save library data: \(reason)", bundle: .main)
        }
    }
}

@Observable
@MainActor
public final class LibraryStore {
    public private(set) var books: [BookRecord] = []
    public private(set) var lastError: String?

    public let storageDirectory: URL
    private let booksDirectory: URL
    private let coversDirectory: URL
    private let indexURL: URL
    private let parser: EPUBParser
    private var chapterCache: [String: ChapterContent] = [:]
    private var imageCache: [String: CGImage] = [:]
    private var imageCacheOrder: [String] = []
    private static let maxCachedImages = 32

    public static var defaultStorageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MagpieReader", isDirectory: true)
    }

    public init(
        storageDirectory: URL = LibraryStore.defaultStorageDirectory,
        parser: EPUBParser = EPUBParser()
    ) {
        self.storageDirectory = storageDirectory
        self.booksDirectory = storageDirectory.appendingPathComponent("Books", isDirectory: true)
        self.coversDirectory = storageDirectory.appendingPathComponent("Covers", isDirectory: true)
        self.indexURL = storageDirectory.appendingPathComponent("library.json")
        self.parser = parser
        createDirectoriesIfNeeded()
        loadIndex()
    }

    public func book(for id: UUID) -> BookRecord? {
        books.first { $0.id == id }
    }

    public func coverURL(for book: BookRecord) -> URL? {
        guard let filename = book.coverFilename else { return nil }
        let url = coversDirectory.appendingPathComponent(filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    public func epubURL(for book: BookRecord) -> URL {
        booksDirectory.appendingPathComponent(book.epubFilename)
    }

    @discardableResult
    public func importBook(from sourceURL: URL) async throws -> BookRecord {
        createDirectoriesIfNeeded()
        let bookID = UUID()
        let epubFilename = "\(bookID.uuidString).epub"
        let destinationURL = booksDirectory.appendingPathComponent(epubFilename)
        let coversDir = coversDirectory
        let epubParser = parser

        // Run security-scoped file copy, ZIP inspection, and cover extraction off the main actor.
        let imported = try await Task.detached(priority: .userInitiated) { () -> (EPUBBookSummary, String?) in
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)

            do {
                let summary = try epubParser.inspect(at: destinationURL)
                var savedCoverFilename: String?
                if let coverPath = summary.metadata.coverPath,
                   let coverData = try? epubParser.extractCoverData(at: destinationURL, coverPath: coverPath),
                   !coverData.isEmpty {
                    let ext = URL(fileURLWithPath: coverPath).pathExtension
                    let coverFilename = ext.isEmpty ? "\(bookID.uuidString).img" : "\(bookID.uuidString).\(ext)"
                    let coverDestination = coversDir.appendingPathComponent(coverFilename)
                    try coverData.write(to: coverDestination, options: .atomic)
                    savedCoverFilename = coverFilename
                }
                return (summary, savedCoverFilename)
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
                throw error
            }
        }.value

        let firstReadable = imported.0.chapterParagraphCounts.firstIndex(where: { $0 > 0 }) ?? 0
        let record = BookRecord(
            id: bookID,
            title: imported.0.metadata.title,
            author: imported.0.metadata.author,
            language: imported.0.metadata.language,
            coverFilename: imported.1,
            epubFilename: epubFilename,
            spinePaths: imported.0.spinePaths,
            chapterParagraphCounts: imported.0.chapterParagraphCounts,
            toc: imported.0.toc,
            position: ReadingPosition(chapterIndex: firstReadable, paragraphIndex: 0),
            progress: 0,
            importedAt: Date(),
            lastOpenedAt: nil
        )

        books.insert(record, at: 0)
        sortBooks()
        try saveIndex()
        lastError = nil
        return record
    }

    public func deleteBook(id: UUID) throws {
        guard let index = books.firstIndex(where: { $0.id == id }) else {
            throw LibraryError.bookNotFound(id)
        }
        let removed = books.remove(at: index)
        try? FileManager.default.removeItem(at: booksDirectory.appendingPathComponent(removed.epubFilename))
        if let cover = removed.coverFilename {
            try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(cover))
        }
        chapterCache = chapterCache.filter { !$0.key.hasPrefix("\(id.uuidString):") }
        let prefix = "\(id.uuidString):"
        imageCache = imageCache.filter { !$0.key.hasPrefix(prefix) }
        imageCacheOrder.removeAll { $0.hasPrefix(prefix) }
        try saveIndex()
    }

    public func loadChapter(bookID: UUID, chapterIndex: Int) async throws -> ChapterContent {
        guard let book = book(for: bookID) else {
            throw LibraryError.bookNotFound(bookID)
        }
        guard chapterIndex >= 0 && chapterIndex < book.spinePaths.count else {
            throw LibraryError.chapterOutOfRange(chapterIndex)
        }

        let cacheKey = "\(bookID.uuidString):\(chapterIndex)"
        if let cached = chapterCache[cacheKey] {
            return cached
        }

        let epubPath = epubURL(for: book)
        let spinePath = book.spinePaths[chapterIndex]
        let fallbackTitle = book.chapterTitle(at: chapterIndex)
        let epubParser = parser

        let chapter = try await Task.detached(priority: .userInitiated) {
            try epubParser.loadChapter(
                at: epubPath,
                spinePath: spinePath,
                chapterIndex: chapterIndex,
                fallbackTitle: fallbackTitle
            )
        }.value

        if chapterCache.count >= 6, let oldestKey = chapterCache.keys.first {
            chapterCache.removeValue(forKey: oldestKey)
        }
        chapterCache[cacheKey] = chapter
        return chapter
    }

    public func cachedChapterImage(bookID: UUID, archivePath: String) -> CGImage? {
        let key = "\(bookID.uuidString):\(archivePath)"
        return imageCache[key]
    }

    public func loadChapterImage(bookID: UUID, archivePath: String) async -> CGImage? {
        let key = "\(bookID.uuidString):\(archivePath)"
        if let cached = imageCache[key] {
            return cached
        }
        guard let book = book(for: bookID) else { return nil }
        let epubPath = epubURL(for: book)
        let epubParser = parser

        let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let data = try? epubParser.extractResourceData(at: epubPath, resourcePath: archivePath) else {
                return nil
            }
            return EPUBParser.decodeImage(from: data)
        }.value

        guard let decoded else { return nil }
        if imageCache[key] == nil {
            imageCacheOrder.append(key)
            if imageCacheOrder.count > Self.maxCachedImages,
               let evicted = imageCacheOrder.first {
                imageCacheOrder.removeFirst()
                imageCache.removeValue(forKey: evicted)
            }
        }
        imageCache[key] = decoded
        return decoded
    }

    public func updatePosition(_ position: ReadingPosition, for bookID: UUID) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        var updated = books[index]
        updated.position = position
        updated.progress = updated.computeProgress(for: position)
        updated.lastOpenedAt = Date()
        books[index] = updated
        sortBooks()
        do {
            try saveIndex()
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func markOpened(bookID: UUID) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].lastOpenedAt = Date()
        sortBooks()
        try? saveIndex()
    }

    // MARK: - Persistence

    private func createDirectoriesIfNeeded() {
        let fm = FileManager.default
        try? fm.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
    }

    private func sortBooks() {
        books.sort { lhs, rhs in
            let lDate = lhs.lastOpenedAt ?? lhs.importedAt
            let rDate = rhs.lastOpenedAt ?? rhs.importedAt
            return lDate > rDate
        }
    }

    private func loadIndex() {
        guard FileManager.default.fileExists(atPath: indexURL.path) else {
            books = []
            return
        }
        do {
            let data = try Data(contentsOf: indexURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            books = try decoder.decode([BookRecord].self, from: data)
            sortBooks()
        } catch {
            lastError = "Failed to load library index: \(error.localizedDescription)"
            books = []
        }
    }

    private func saveIndex() throws {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(books)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            throw LibraryError.persistenceFailed(error.localizedDescription)
        }
    }
}
