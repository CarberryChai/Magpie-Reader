import CoreGraphics
import Foundation
import Observation
import Synchronization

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

private struct LibraryIndexEnvelope: Codable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let books: [BookRecord]
}

private final class IndexWriteCoordinator: Sendable {
    private let latestWrittenGeneration = Mutex<UInt64>(0)

    func write(books: [BookRecord], generation: UInt64, to indexURL: URL) throws {
        try latestWrittenGeneration.withLock { latest in
            guard generation >= latest else { return }
            do {
                let envelope = LibraryIndexEnvelope(
                    schemaVersion: LibraryIndexEnvelope.currentSchemaVersion,
                    books: books
                )
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(envelope)
                try data.write(to: indexURL, options: .atomic)
                latest = generation
            } catch {
                throw LibraryError.persistenceFailed(error.localizedDescription)
            }
        }
    }
}

@Observable
@MainActor
public final class LibraryStore {
    public static let defaultMaxCachedImageCount = 32
    public static let defaultMaxImageCacheBytes = 64 * 1024 * 1024
    public static let defaultPositionSaveDebounceInterval: Duration = .seconds(2)

    public private(set) var books: [BookRecord] = []
    public private(set) var lastError: String?

    public let storageDirectory: URL
    private let booksDirectory: URL
    private let coversDirectory: URL
    private let indexURL: URL
    private let parser: EPUBParser

    @ObservationIgnored private var chapterCache: [String: ChapterContent] = [:]
    @ObservationIgnored private var imageCache: [String: CGImage] = [:]
    @ObservationIgnored private var imageCacheOrder: [String] = []
    @ObservationIgnored private var imageCacheCosts: [String: Int] = [:]
    @ObservationIgnored internal private(set) var imageCacheBytes: Int = 0
    @ObservationIgnored private let maxCachedImages: Int
    @ObservationIgnored private let maxImageCacheBytes: Int
    @ObservationIgnored private let positionSaveDebounceInterval: Duration

    @ObservationIgnored private let writeCoordinator = IndexWriteCoordinator()
    @ObservationIgnored private var saveGeneration: UInt64 = 0
    @ObservationIgnored private var hasPendingSave = false
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var inFlightSaveTask: Task<Void, Never>?

    public static var defaultStorageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MagpieReader", isDirectory: true)
    }

    public init(
        storageDirectory: URL = LibraryStore.defaultStorageDirectory,
        parser: EPUBParser = EPUBParser(),
        maxCachedImages: Int = LibraryStore.defaultMaxCachedImageCount,
        maxImageCacheBytes: Int = LibraryStore.defaultMaxImageCacheBytes,
        positionSaveDebounceInterval: Duration = LibraryStore.defaultPositionSaveDebounceInterval
    ) {
        self.storageDirectory = storageDirectory
        self.booksDirectory = storageDirectory.appendingPathComponent("Books", isDirectory: true)
        self.coversDirectory = storageDirectory.appendingPathComponent("Covers", isDirectory: true)
        self.indexURL = storageDirectory.appendingPathComponent("library.json")
        self.parser = parser
        self.maxCachedImages = max(1, maxCachedImages)
        self.maxImageCacheBytes = max(1, maxImageCacheBytes)
        self.positionSaveDebounceInterval = positionSaveDebounceInterval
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

        let firstReadable = imported.0.chapterBlockCounts.firstIndex(where: { $0 > 0 }) ?? 0
        let record = BookRecord(
            id: bookID,
            title: imported.0.metadata.title,
            author: imported.0.metadata.author,
            language: imported.0.metadata.language,
            coverFilename: imported.1,
            epubFilename: epubFilename,
            spinePaths: imported.0.spinePaths,
            chapterParagraphCounts: imported.0.chapterParagraphCounts,
            chapterBlockCounts: imported.0.chapterBlockCounts,
            toc: imported.0.toc,
            position: ReadingPosition(chapterIndex: firstReadable, paragraphIndex: 0),
            progress: 0,
            importedAt: Date(),
            lastOpenedAt: nil
        )

        cancelPendingDebouncedSave()
        let previousBooks = books
        books.insert(record, at: 0)
        sortBooks()
        do {
            try await saveIndexAsync()
            hasPendingSave = false
            lastError = nil
            return record
        } catch {
            books = previousBooks
            try? FileManager.default.removeItem(at: destinationURL)
            if let savedCover = imported.1 {
                try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(savedCover))
            }
            lastError = error.localizedDescription
            throw error
        }
    }

    public func deleteBook(id: UUID) throws {
        guard let index = books.firstIndex(where: { $0.id == id }) else {
            throw LibraryError.bookNotFound(id)
        }
        cancelPendingDebouncedSave()
        let previousBooks = books
        let removed = books.remove(at: index)
        do {
            try saveIndexImmediate()
        } catch {
            books = previousBooks
            lastError = error.localizedDescription
            throw error
        }

        hasPendingSave = false
        lastError = nil

        try? FileManager.default.removeItem(at: booksDirectory.appendingPathComponent(removed.epubFilename))
        if let cover = removed.coverFilename {
            try? FileManager.default.removeItem(at: coversDirectory.appendingPathComponent(cover))
        }
        let prefix = "\(id.uuidString):"
        chapterCache = chapterCache.filter { !$0.key.hasPrefix(prefix) }
        evictCachedImages(withPrefix: prefix)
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

    public func loadChapterImage(
        bookID: UUID,
        archivePath: String,
        maxPixelDimension: Int = EPUBParser.defaultMaxImagePixelDimension
    ) async -> CGImage? {
        let key = "\(bookID.uuidString):\(archivePath)"
        if let cached = imageCache[key] {
            touchImageCacheKey(key)
            return cached
        }
        guard let book = book(for: bookID) else { return nil }
        let epubPath = epubURL(for: book)
        let epubParser = parser

        let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let data = try? epubParser.extractResourceData(at: epubPath, resourcePath: archivePath) else {
                return nil
            }
            return EPUBParser.decodeImage(from: data, maxPixelDimension: maxPixelDimension)
        }.value

        guard let decoded else { return nil }
        insertIntoImageCache(decoded, forKey: key)
        return decoded
    }

    public func updatePosition(
        _ position: ReadingPosition,
        for bookID: UUID,
        currentParagraphLength: Int? = nil
    ) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        var updated = books[index]
        let clamped = updated.clampedPosition(position)
        updated.position = clamped

        let resolvedLength: Int?
        if let currentParagraphLength {
            resolvedLength = currentParagraphLength
        } else if updated.totalParagraphs == 1,
                  let cachedChapter = chapterCache["\(bookID.uuidString):\(clamped.chapterIndex)"],
                  cachedChapter.paragraphs.indices.contains(clamped.paragraphIndex) {
            resolvedLength = cachedChapter.paragraphs[clamped.paragraphIndex].text.count
        } else {
            resolvedLength = nil
        }

        updated.progress = updated.computeProgress(for: clamped, currentParagraphLength: resolvedLength)
        updated.lastOpenedAt = Date()
        books[index] = updated
        sortBooks()
        scheduleDebouncedSave()
    }

    public func flushPendingSaves() async {
        cancelPendingDebouncedSave()
        if let inFlight = inFlightSaveTask {
            await inFlight.value
        }
        guard hasPendingSave else { return }
        let generation = nextSaveGeneration()
        let snapshot = books
        let coordinator = writeCoordinator
        let targetURL = indexURL
        do {
            try await Task.detached(priority: .utility) {
                try coordinator.write(books: snapshot, generation: generation, to: targetURL)
            }.value
            if saveGeneration == generation {
                hasPendingSave = false
            }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func markOpened(bookID: UUID) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].lastOpenedAt = Date()
        sortBooks()
        cancelPendingDebouncedSave()
        do {
            try saveIndexImmediate()
            hasPendingSave = false
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - Image Cache Helpers

    private static func estimatedByteCost(of image: CGImage) -> Int {
        let rowBytes = max(image.bytesPerRow, image.width * 4)
        let (total, overflow) = rowBytes.multipliedReportingOverflow(by: max(image.height, 1))
        return overflow ? Int.max : max(total, 1)
    }

    private func touchImageCacheKey(_ key: String) {
        if let existingIndex = imageCacheOrder.firstIndex(of: key) {
            imageCacheOrder.remove(at: existingIndex)
            imageCacheOrder.append(key)
        }
    }

    private func insertIntoImageCache(_ image: CGImage, forKey key: String) {
        let cost = Self.estimatedByteCost(of: image)
        guard cost <= maxImageCacheBytes else { return }

        if let oldCost = imageCacheCosts.removeValue(forKey: key) {
            imageCacheBytes = max(0, imageCacheBytes - oldCost)
            imageCacheOrder.removeAll { $0 == key }
        }

        while !imageCacheOrder.isEmpty &&
                (imageCacheOrder.count >= maxCachedImages || imageCacheBytes + cost > maxImageCacheBytes) {
            let evictedKey = imageCacheOrder.removeFirst()
            imageCache.removeValue(forKey: evictedKey)
            if let evictedCost = imageCacheCosts.removeValue(forKey: evictedKey) {
                imageCacheBytes = max(0, imageCacheBytes - evictedCost)
            }
        }

        imageCache[key] = image
        imageCacheCosts[key] = cost
        imageCacheOrder.append(key)
        imageCacheBytes += cost
    }

    private func evictCachedImages(withPrefix prefix: String) {
        let keysToRemove = imageCacheOrder.filter { $0.hasPrefix(prefix) }
        for key in keysToRemove {
            imageCache.removeValue(forKey: key)
            if let cost = imageCacheCosts.removeValue(forKey: key) {
                imageCacheBytes = max(0, imageCacheBytes - cost)
            }
        }
        imageCacheOrder.removeAll { $0.hasPrefix(prefix) }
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

    private func nextSaveGeneration() -> UInt64 {
        saveGeneration &+= 1
        return saveGeneration
    }

    private func cancelPendingDebouncedSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
    }

    private func scheduleDebouncedSave() {
        let scheduledGeneration = nextSaveGeneration()
        hasPendingSave = true
        cancelPendingDebouncedSave()

        let delay = positionSaveDebounceInterval
        pendingSaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.performDebouncedSave(expectedGeneration: scheduledGeneration)
        }
    }

    private func performDebouncedSave(expectedGeneration: UInt64) async {
        guard hasPendingSave, saveGeneration == expectedGeneration else { return }
        let snapshot = books
        let coordinator = writeCoordinator
        let targetURL = indexURL

        let task = Task { [weak self] in
            do {
                try await Task.detached(priority: .utility) {
                    try coordinator.write(books: snapshot, generation: expectedGeneration, to: targetURL)
                }.value
                guard let self else { return }
                if self.saveGeneration == expectedGeneration {
                    self.hasPendingSave = false
                }
                self.lastError = nil
            } catch {
                guard let self else { return }
                self.lastError = error.localizedDescription
            }
        }
        inFlightSaveTask = task
        await task.value
        if saveGeneration == expectedGeneration {
            inFlightSaveTask = nil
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
            if let envelope = try? decoder.decode(LibraryIndexEnvelope.self, from: data) {
                books = envelope.books
            } else {
                books = try decoder.decode([BookRecord].self, from: data)
            }
            sortBooks()
            lastError = nil
        } catch {
            let backupFilename = backupCorruptIndexFile()
            let recovered = recoverBooksFromDisk()
            books = recovered
            sortBooks()

            if !recovered.isEmpty {
                try? saveIndexImmediate()
            }

            let backupNote = backupFilename.map { " Backed up corrupt index to \($0)." } ?? ""
            let recoveryNote = recovered.isEmpty
                ? " No recoverable books were found on disk."
                : " Recovered \(recovered.count) book(s) from disk."
            lastError = "Failed to load library index: \(error.localizedDescription).\(backupNote)\(recoveryNote)"
        }
    }

    private func backupCorruptIndexFile() -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: indexURL.path) else { return nil }
        let timestamp = Int(Date().timeIntervalSince1970)
        var candidate = storageDirectory.appendingPathComponent("library.json.corrupt-\(timestamp)")
        var suffix = 1
        while fm.fileExists(atPath: candidate.path) {
            candidate = storageDirectory.appendingPathComponent("library.json.corrupt-\(timestamp)-\(suffix)")
            suffix += 1
        }
        do {
            try fm.moveItem(at: indexURL, to: candidate)
            return candidate.lastPathComponent
        } catch {
            do {
                try fm.copyItem(at: indexURL, to: candidate)
                return candidate.lastPathComponent
            } catch {
                return nil
            }
        }
    }

    private func recoverBooksFromDisk() -> [BookRecord] {
        let fm = FileManager.default
        guard let epubFiles = try? fm.contentsOfDirectory(
            at: booksDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let coverFiles = (try? fm.contentsOfDirectory(
            at: coversDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        var coverByStem: [String: String] = [:]
        for coverURL in coverFiles {
            let stem = coverURL.deletingPathExtension().lastPathComponent
            if coverByStem[stem] == nil {
                coverByStem[stem] = coverURL.lastPathComponent
            }
        }

        var recovered: [BookRecord] = []
        for fileURL in epubFiles where fileURL.pathExtension.lowercased() == "epub" {
            guard let summary = try? parser.inspect(at: fileURL) else { continue }
            let stem = fileURL.deletingPathExtension().lastPathComponent
            let bookID = UUID(uuidString: stem) ?? UUID()
            let resourceValues = try? fileURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let importedAt = resourceValues?.creationDate ?? resourceValues?.contentModificationDate ?? Date()
            let firstReadable = summary.chapterBlockCounts.firstIndex(where: { $0 > 0 }) ?? 0

            let record = BookRecord(
                id: bookID,
                title: summary.metadata.title,
                author: summary.metadata.author,
                language: summary.metadata.language,
                coverFilename: coverByStem[stem],
                epubFilename: fileURL.lastPathComponent,
                spinePaths: summary.spinePaths,
                chapterParagraphCounts: summary.chapterParagraphCounts,
                chapterBlockCounts: summary.chapterBlockCounts,
                toc: summary.toc,
                position: ReadingPosition(chapterIndex: firstReadable, paragraphIndex: 0),
                progress: 0,
                importedAt: importedAt,
                lastOpenedAt: nil
            )
            recovered.append(record)
        }
        return recovered
    }

    private func saveIndexImmediate() throws {
        let generation = nextSaveGeneration()
        try writeCoordinator.write(books: books, generation: generation, to: indexURL)
    }

    private func saveIndexAsync() async throws {
        let generation = nextSaveGeneration()
        let snapshot = books
        let coordinator = writeCoordinator
        let targetURL = indexURL
        try await Task.detached(priority: .userInitiated) {
            try coordinator.write(books: snapshot, generation: generation, to: targetURL)
        }.value
    }
}
