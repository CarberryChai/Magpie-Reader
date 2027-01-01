import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import ZIPFoundation
@testable import MagpieCore

@Suite("LibraryStore")
@MainActor
struct LibraryStoreTests {
    @Test func importsPersistsUpdatesProgressAndDeletesBook() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-library")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: rootDir)

        let store = LibraryStore(storageDirectory: storageDir)
        let imported = try await store.importBook(from: sourceEPUB)

        #expect(store.books.count == 1)
        #expect(imported.title == "Magpie Tales")
        #expect(imported.progress == 0)
        #expect(FileManager.default.fileExists(atPath: store.epubURL(for: imported).path))
        let coverURL = try #require(store.coverURL(for: imported))
        #expect(FileManager.default.fileExists(atPath: coverURL.path))

        // Verify schemaVersion is written to library.json.
        let rawIndex = try Data(contentsOf: storageDir.appendingPathComponent("library.json"))
        let jsonObject = try #require(try JSONSerialization.jsonObject(with: rawIndex) as? [String: Any])
        #expect(jsonObject["schemaVersion"] as? Int == 1)

        // Advance to chapter 1 (second chapter), paragraph 0 (75% progress).
        store.updatePosition(ReadingPosition(chapterIndex: 1, paragraphIndex: 0), for: imported.id)
        let midBook = try #require(store.book(for: imported.id))
        #expect(midBook.progress == 0.75)

        await store.flushPendingSaves()

        // Reload from disk with a new store instance.
        let reloaded = LibraryStore(storageDirectory: storageDir)
        #expect(reloaded.books.count == 1)
        #expect(reloaded.books[0].position == ReadingPosition(chapterIndex: 1, paragraphIndex: 0))
        #expect(reloaded.books[0].progress == 0.75)

        let chapter = try await reloaded.loadChapter(bookID: imported.id, chapterIndex: 1)
        #expect(chapter.paragraphs.count == 2)

        // Delete removes both index entry and sandbox files.
        try reloaded.deleteBook(id: imported.id)
        #expect(reloaded.books.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reloaded.epubURL(for: imported).path))
        #expect(!FileManager.default.fileExists(atPath: coverURL.path))
    }

    @Test func computesMonotonicProgressAcrossChaptersAndCharOffsets() {
        let book = BookRecord(
            title: "Test",
            author: "Author",
            epubFilename: "test.epub",
            spinePaths: ["c1.xhtml", "c2.xhtml"],
            chapterParagraphCounts: [3, 2],
            toc: []
        )

        #expect(book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0)) == 0.0)
        #expect(book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 1)) == 0.25)
        #expect(book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 2)) == 0.5)
        #expect(book.computeProgress(for: ReadingPosition(chapterIndex: 1, paragraphIndex: 0)) == 0.75)
        #expect(book.computeProgress(for: ReadingPosition(chapterIndex: 1, paragraphIndex: 1)) == 1.0)

        // Progress advances monotonically with charOffset inside a long paragraph.
        let p0Start = book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 0))
        let p0Mid = book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 250))
        let p0Late = book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 1000))
        let p1Start = book.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 1, charOffset: 0))
        #expect(p0Start < p0Mid)
        #expect(p0Mid < p0Late)
        #expect(p0Late < p1Start)

        // With explicit paragraph length, start of the final paragraph does not jump to 100%.
        let lastStart = book.computeProgress(
            for: ReadingPosition(chapterIndex: 1, paragraphIndex: 1, charOffset: 0),
            currentParagraphLength: 1000
        )
        let lastHalf = book.computeProgress(
            for: ReadingPosition(chapterIndex: 1, paragraphIndex: 1, charOffset: 500),
            currentParagraphLength: 1000
        )
        let lastEnd = book.computeProgress(
            for: ReadingPosition(chapterIndex: 1, paragraphIndex: 1, charOffset: 1000),
            currentParagraphLength: 1000
        )
        #expect(lastStart == 0.8)
        #expect(lastHalf == 0.9)
        #expect(lastEnd == 1.0)

        // Single-paragraph book advances smoothly with charOffset instead of stalling at 0%.
        let singleParagraphBook = BookRecord(
            title: "Essay",
            author: "Author",
            epubFilename: "essay.epub",
            spinePaths: ["c1.xhtml"],
            chapterParagraphCounts: [1],
            toc: []
        )
        #expect(singleParagraphBook.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 0)) == 0.0)
        #expect(singleParagraphBook.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 250)) == 0.5)
        #expect(singleParagraphBook.computeProgress(
            for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 400),
            currentParagraphLength: 1000
        ) == 0.4)

        // Image-only book tracks progress across image chapters.
        let illustratedBook = BookRecord(
            title: "Comics",
            author: "Artist",
            epubFilename: "comics.epub",
            spinePaths: ["p0.xhtml", "p1.xhtml", "p2.xhtml"],
            chapterParagraphCounts: [0, 0, 0],
            chapterBlockCounts: [1, 1, 1],
            toc: []
        )
        #expect(illustratedBook.firstReadableChapterIndex == 0)
        #expect(illustratedBook.nextReadableChapterIndex(after: 0) == 1)
        #expect(illustratedBook.computeProgress(for: ReadingPosition(chapterIndex: 0, paragraphIndex: 0)) == 0.0)
        #expect(illustratedBook.computeProgress(for: ReadingPosition(chapterIndex: 1, paragraphIndex: 0)) == 0.5)
        #expect(illustratedBook.computeProgress(for: ReadingPosition(chapterIndex: 2, paragraphIndex: 0)) == 1.0)
    }

    @Test func preservesValidImageOnlyOpeningChapterAndSkipsTrulyEmptyOpeningChapter() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-library-cover")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let imageCoverEPUB = try TestEPUBFactory.makeCoverFirstAndEdgeCaseEPUB(in: rootDir)

        let store = LibraryStore(storageDirectory: storageDir)
        let importedWithImageCover = try await store.importBook(from: imageCoverEPUB)

        // cover.xhtml contains a valid SVG cover image, so it is readable and not skipped.
        #expect(importedWithImageCover.chapterParagraphCounts[0] == 0)
        #expect(importedWithImageCover.chapterBlockCounts?[0] == 1)
        #expect(importedWithImageCover.firstReadableChapterIndex == 0)
        #expect(importedWithImageCover.position == ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        #expect(importedWithImageCover.progress == 0.0)

        // A truly empty opening chapter (no text and no valid images) is skipped.
        let trulyEmptyOpeningEPUB = try Self.makeTrulyEmptyOpeningChapterEPUB(in: rootDir)
        let importedEmptyOpening = try await store.importBook(from: trulyEmptyOpeningEPUB)
        #expect(importedEmptyOpening.chapterParagraphCounts[0] == 0)
        #expect(importedEmptyOpening.chapterBlockCounts?[0] == 0)
        #expect(importedEmptyOpening.firstReadableChapterIndex == 1)
        #expect(importedEmptyOpening.position == ReadingPosition(chapterIndex: 1, paragraphIndex: 0))
    }

    @Test func navigatesAroundInteriorEmptyChapters() {
        let book = BookRecord(
            title: "Dividers",
            author: "Author",
            epubFilename: "dividers.epub",
            spinePaths: ["c0.html", "c1.html", "c2.html", "c3.html", "c4.html"],
            chapterParagraphCounts: [2, 0, 3, 0, 2],
            toc: []
        )

        #expect(book.nextReadableChapterIndex(after: 0) == 2)
        #expect(book.nextReadableChapterIndex(after: 2) == 4)
        #expect(book.nextReadableChapterIndex(after: 4) == nil)
        #expect(book.previousReadableChapterIndex(before: 4) == 2)
        #expect(book.previousReadableChapterIndex(before: 2) == 0)
        #expect(book.previousReadableChapterIndex(before: 0) == nil)
        #expect(book.nearestReadableChapterIndex(from: 1, preferForward: true) == 2)
        #expect(book.nearestReadableChapterIndex(from: 1, preferForward: false) == 0)
        #expect(book.nearestReadableChapterIndex(from: 2, preferForward: true) == 2)

        let withImageInterior = BookRecord(
            title: "Illustrated Dividers",
            author: "Author",
            epubFilename: "illus.epub",
            spinePaths: ["c0.html", "c1.html", "c2.html"],
            chapterParagraphCounts: [2, 0, 3],
            chapterBlockCounts: [2, 1, 3],
            toc: []
        )
        #expect(withImageInterior.nextReadableChapterIndex(after: 0) == 1)
        #expect(withImageInterior.previousReadableChapterIndex(before: 2) == 1)
    }

    @Test func backsUpCorruptIndexAndRecoversBooksFromDisk() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-corrupt-index")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: rootDir)

        let initialStore = LibraryStore(storageDirectory: storageDir)
        let imported = try await initialStore.importBook(from: sourceEPUB)
        #expect(initialStore.books.count == 1)

        // Corrupt library.json on disk.
        let indexURL = storageDir.appendingPathComponent("library.json")
        let corruptPayload = Data("{ corrupt json".utf8)
        try corruptPayload.write(to: indexURL, options: .atomic)

        // Reloading must back up the corrupt file, recover the EPUB from Books/, and set lastError.
        let recoveredStore = LibraryStore(storageDirectory: storageDir)
        #expect(recoveredStore.lastError != nil)
        #expect(recoveredStore.books.count == 1)
        #expect(recoveredStore.books[0].id == imported.id)
        #expect(recoveredStore.books[0].title == "Magpie Tales")
        #expect(recoveredStore.coverURL(for: recoveredStore.books[0]) != nil)

        let contents = try FileManager.default.contentsOfDirectory(at: storageDir, includingPropertiesForKeys: nil)
        let backups = contents.filter { $0.lastPathComponent.hasPrefix("library.json.corrupt-") }
        #expect(backups.count == 1)
        #expect(try Data(contentsOf: backups[0]) == corruptPayload)
    }

    @Test func decodesLegacyVersionlessLibraryIndex() throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-legacy-index")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)

        let legacyBook = BookRecord(
            title: "Legacy Novel",
            author: "Old Author",
            epubFilename: "legacy.epub",
            spinePaths: ["ch1.xhtml", "ch2.xhtml"],
            chapterParagraphCounts: [4, 2],
            toc: [],
            position: ReadingPosition(chapterIndex: 1, paragraphIndex: 1)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacyData = try encoder.encode([legacyBook])
        try legacyData.write(to: storageDir.appendingPathComponent("library.json"), options: .atomic)

        let store = LibraryStore(storageDirectory: storageDir)
        #expect(store.lastError == nil)
        #expect(store.books.count == 1)
        #expect(store.books[0].title == "Legacy Novel")
        #expect(store.books[0].position == ReadingPosition(chapterIndex: 1, paragraphIndex: 1))
    }

    @Test func rollsBackImportAndDeleteWhenIndexSaveFails() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-rollback")
        defer {
            let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storageDir.path)
            try? FileManager.default.removeItem(at: rootDir)
        }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: rootDir)

        let store = LibraryStore(storageDirectory: storageDir)
        let existing = try await store.importBook(from: sourceEPUB)
        let existingEPUBURL = store.epubURL(for: existing)
        let existingCoverURL = try #require(store.coverURL(for: existing))

        // Block writing library.json by replacing it with a directory.
        let indexURL = storageDir.appendingPathComponent("library.json")
        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: true)

        // Failed import rolls back in-memory list and deletes newly copied EPUB/cover files.
        let booksBeforeFailedImport = try FileManager.default.contentsOfDirectory(
            at: storageDir.appendingPathComponent("Books", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        await #expect(throws: Error.self) {
            _ = try await store.importBook(from: sourceEPUB)
        }
        #expect(store.books.count == 1)
        #expect(store.books[0].id == existing.id)
        #expect(store.lastError != nil)
        let booksAfterFailedImport = try FileManager.default.contentsOfDirectory(
            at: storageDir.appendingPathComponent("Books", isDirectory: true),
            includingPropertiesForKeys: nil
        )
        #expect(booksAfterFailedImport.count == booksBeforeFailedImport.count)

        // Failed delete rolls back in-memory list and preserves EPUB & cover on disk.
        #expect(throws: Error.self) {
            try store.deleteBook(id: existing.id)
        }
        #expect(store.books.count == 1)
        #expect(store.books[0].id == existing.id)
        #expect(FileManager.default.fileExists(atPath: existingEPUBURL.path))
        #expect(FileManager.default.fileExists(atPath: existingCoverURL.path))
        #expect(store.lastError != nil)

        // Restoring writability and succeeding clears lastError.
        try FileManager.default.removeItem(at: indexURL)
        try store.deleteBook(id: existing.id)
        #expect(store.books.isEmpty)
        #expect(store.lastError == nil)
        #expect(!FileManager.default.fileExists(atPath: existingEPUBURL.path))
    }

    @Test func clampsOutOfBoundsAndNegativeReadingPositionsOnDecodeAndUpdate() async throws {
        // Negative values clamp to 0 on ReadingPosition decode.
        let negativePosJSON = Data(#"{"chapterIndex": -4, "paragraphIndex": -2, "charOffset": -99}"#.utf8)
        let decodedPos = try JSONDecoder().decode(ReadingPosition.self, from: negativePosJSON)
        #expect(decodedPos == ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 0))

        // Out-of-bounds position in BookRecord JSON clamps to valid book bounds on decode.
        let bookID = UUID()
        let outOfBoundsRecordJSON = Data("""
        {
          "id": "\(bookID.uuidString)",
          "title": "Bounded",
          "author": "Author",
          "epubFilename": "bounded.epub",
          "spinePaths": ["c0.xhtml", "c1.xhtml"],
          "chapterParagraphCounts": [3, 2],
          "toc": [],
          "position": { "chapterIndex": 99, "paragraphIndex": 50, "charOffset": 42 },
          "progress": 2.5,
          "importedAt": "2027-01-01T00:00:00Z"
        }
        """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedRecord = try decoder.decode(BookRecord.self, from: outOfBoundsRecordJSON)
        #expect(decodedRecord.position == ReadingPosition(chapterIndex: 1, paragraphIndex: 1, charOffset: 0))
        #expect(decodedRecord.progress == 1.0)

        // Updating via LibraryStore also clamps out-of-bounds positions.
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-clamp-update")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: rootDir)

        let store = LibraryStore(storageDirectory: storageDir)
        let imported = try await store.importBook(from: sourceEPUB)
        store.updatePosition(ReadingPosition(chapterIndex: 100, paragraphIndex: 200, charOffset: 50), for: imported.id)
        let updated = try #require(store.book(for: imported.id))
        #expect(updated.position == ReadingPosition(chapterIndex: 1, paragraphIndex: 1, charOffset: 0))
    }

    @Test func debouncesPositionSavesFlushesExplicitlyAndReportsMarkOpenedErrors() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-debounce")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: rootDir)

        let store = LibraryStore(
            storageDirectory: storageDir,
            positionSaveDebounceInterval: .milliseconds(250)
        )
        let imported = try await store.importBook(from: sourceEPUB)

        // Rapid updates update in-memory immediately without writing to disk synchronously.
        store.updatePosition(ReadingPosition(chapterIndex: 0, paragraphIndex: 1), for: imported.id)
        store.updatePosition(ReadingPosition(chapterIndex: 0, paragraphIndex: 2), for: imported.id)
        #expect(store.book(for: imported.id)?.position == ReadingPosition(chapterIndex: 0, paragraphIndex: 2))

        let beforeFlush = LibraryStore(storageDirectory: storageDir)
        #expect(beforeFlush.books[0].position == ReadingPosition(chapterIndex: 0, paragraphIndex: 0))

        // Explicit flush persists immediately.
        await store.flushPendingSaves()
        let afterFlush = LibraryStore(storageDirectory: storageDir)
        #expect(afterFlush.books[0].position == ReadingPosition(chapterIndex: 0, paragraphIndex: 2))

        // Subsequent update persists automatically after the debounce delay.
        store.updatePosition(ReadingPosition(chapterIndex: 1, paragraphIndex: 0), for: imported.id)
        try await Task.sleep(for: .milliseconds(450))
        let afterDebounce = LibraryStore(storageDirectory: storageDir)
        #expect(afterDebounce.books[0].position == ReadingPosition(chapterIndex: 1, paragraphIndex: 0))

        // markOpened records persistence errors to lastError and clears them on subsequent success.
        let indexURL = storageDir.appendingPathComponent("library.json")
        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: true)

        store.markOpened(bookID: imported.id)
        #expect(store.lastError != nil)

        try FileManager.default.removeItem(at: indexURL)
        store.markOpened(bookID: imported.id)
        #expect(store.lastError == nil)
    }

    @Test func boundsImageCacheByEstimatedByteCost() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-img-cache")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let epubURL = try Self.makeMultiImageEPUB(in: rootDir, imageDimension: 256, imageCount: 3)
        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)

        // Each 256x256 RGBA image is ~262 KB. Budget of 600 KB fits at most 2 images despite count cap 32.
        let budgetBytes = 600 * 1024
        let store = LibraryStore(
            storageDirectory: storageDir,
            maxCachedImages: 32,
            maxImageCacheBytes: budgetBytes
        )
        let book = try await store.importBook(from: epubURL)

        let img0 = await store.loadChapterImage(bookID: book.id, archivePath: "OEBPS/images/img0.png")
        let img1 = await store.loadChapterImage(bookID: book.id, archivePath: "OEBPS/images/img1.png")
        #expect(img0 != nil)
        #expect(img1 != nil)
        #expect(store.cachedChapterImage(bookID: book.id, archivePath: "OEBPS/images/img0.png") != nil)
        #expect(store.cachedChapterImage(bookID: book.id, archivePath: "OEBPS/images/img1.png") != nil)
        #expect(store.imageCacheBytes <= budgetBytes)

        // Loading a third image must evict img0 to stay within byte budget.
        let img2 = await store.loadChapterImage(bookID: book.id, archivePath: "OEBPS/images/img2.png")
        #expect(img2 != nil)
        #expect(store.imageCacheBytes <= budgetBytes)
        #expect(store.cachedChapterImage(bookID: book.id, archivePath: "OEBPS/images/img0.png") == nil)
        #expect(store.cachedChapterImage(bookID: book.id, archivePath: "OEBPS/images/img1.png") != nil)
        #expect(store.cachedChapterImage(bookID: book.id, archivePath: "OEBPS/images/img2.png") != nil)

        try store.deleteBook(id: book.id)
        #expect(store.imageCacheBytes == 0)
    }

    @Test func persistsAndRestoresImageBlockIndexAcrossRelaunchAndDecodesLegacyJSON() async throws {
        // Legacy JSON lacking imageBlockIndex decodes cleanly with nil.
        let legacyJSON = Data(#"{"chapterIndex": 1, "paragraphIndex": 2, "charOffset": 14}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(ReadingPosition.self, from: legacyJSON)
        #expect(decodedLegacy == ReadingPosition(chapterIndex: 1, paragraphIndex: 2, charOffset: 14, imageBlockIndex: nil))

        // Negative imageBlockIndex clamps to 0 on decode, and positive values round-trip cleanly.
        let negativeImageJSON = Data(#"{"chapterIndex": 0, "paragraphIndex": 0, "charOffset": 0, "imageBlockIndex": -3}"#.utf8)
        let decodedNegative = try JSONDecoder().decode(ReadingPosition.self, from: negativeImageJSON)
        #expect(decodedNegative.imageBlockIndex == 0)

        let original = ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 0, imageBlockIndex: 2)
        let roundTripped = try JSONDecoder().decode(ReadingPosition.self, from: try JSONEncoder().encode(original))
        #expect(roundTripped == original)

        // Persist mid-chapter image-only page across LibraryStore relaunch and restore exact page via PageAnchor.
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-img-pos")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let epubURL = try Self.makeMultiImageEPUB(in: rootDir, imageDimension: 240, imageCount: 3)
        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let store = LibraryStore(storageDirectory: storageDir)
        let book = try await store.importBook(from: epubURL)
        let chapter = try await store.loadChapter(bookID: book.id, chapterIndex: 0)

        let pages = ChapterPaginator.paginate(
            chapter: chapter,
            pageSize: CGSize(width: 300, height: 260),
            appearance: ReaderAppearance()
        )
        #expect(pages.count >= 3)
        let targetAnchor = try #require(pages[1].anchor)
        #expect(targetAnchor.imageBlockIndex == 1)

        store.updatePosition(
            ReadingPosition(
                chapterIndex: 0,
                paragraphIndex: targetAnchor.paragraphIndex,
                charOffset: targetAnchor.charOffset,
                imageBlockIndex: targetAnchor.imageBlockIndex
            ),
            for: book.id
        )
        await store.flushPendingSaves()

        let reloaded = LibraryStore(storageDirectory: storageDir)
        let restoredPosition = try #require(reloaded.book(for: book.id)?.position)
        #expect(restoredPosition.imageBlockIndex == 1)

        let restoredAnchor = PageAnchor(
            paragraphIndex: restoredPosition.paragraphIndex,
            charOffset: restoredPosition.charOffset,
            imageBlockIndex: restoredPosition.imageBlockIndex
        )
        #expect(ChapterPaginator.pageIndex(in: pages, containing: restoredAnchor) == 1)

        // Out-of-bounds imageBlockIndex clamps to last block in chapter, and drops when chapter is clamped.
        let clampedSameChapter = book.clampedPosition(
            ReadingPosition(chapterIndex: 0, paragraphIndex: 0, charOffset: 0, imageBlockIndex: 99)
        )
        #expect(clampedSameChapter.imageBlockIndex == 2)
        let clampedOtherChapter = book.clampedPosition(
            ReadingPosition(chapterIndex: 9, paragraphIndex: 0, charOffset: 0, imageBlockIndex: 1)
        )
        #expect(clampedOtherChapter.imageBlockIndex == nil)
    }

    // MARK: - Helpers

    private static func makeTrulyEmptyOpeningChapterEPUB(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("empty-opening.epub")
        let archive = try Archive(url: url, accessMode: .create)
        let entries: [(String, Data, CompressionMethod)] = [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Empty Opening</dc:title>
                    <dc:creator>Author</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="c0" href="blank.xhtml" media-type="application/xhtml+xml"/>
                    <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="c0"/>
                    <itemref idref="c1"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("OEBPS/blank.xhtml", Data("<html><head><title>Blank</title></head><body>   </body></html>".utf8), .deflate),
            ("OEBPS/ch1.xhtml", Data("<html><body><p>First real paragraph.</p></body></html>".utf8), .deflate),
        ]
        for (path, data, method) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: method) { pos, size in
                let start = Int(pos)
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        return url
    }

    private static func makeMultiImageEPUB(in directory: URL, imageDimension: Int, imageCount: Int) throws -> URL {
        let url = directory.appendingPathComponent("multi-image.epub")
        let archive = try Archive(url: url, accessMode: .create)
        let manifestImages = (0..<imageCount).map {
            "<item id=\"img\($0)\" href=\"images/img\($0).png\" media-type=\"image/png\"/>"
        }.joined(separator: "\n")
        let bodyImages = (0..<imageCount).map {
            "<p><img src=\"images/img\($0).png\"/></p>"
        }.joined(separator: "\n")

        var entries: [(String, Data, CompressionMethod)] = [
            ("mimetype", Data("application/epub+zip".utf8), .none),
            ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8), .deflate),
            ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Image Gallery</dc:title>
                    <dc:creator>Artist</dc:creator>
                  </metadata>
                  <manifest>
                    <item id="c0" href="ch0.xhtml" media-type="application/xhtml+xml"/>
                    \(manifestImages)
                  </manifest>
                  <spine>
                    <itemref idref="c0"/>
                  </spine>
                </package>
                """.utf8), .deflate),
            ("OEBPS/ch0.xhtml", Data("<html><body>\(bodyImages)</body></html>".utf8), .deflate),
        ]

        for i in 0..<imageCount {
            let png = try makeSolidPNG(width: imageDimension, height: imageDimension, shade: CGFloat(i + 1) / CGFloat(imageCount + 1))
            entries.append(("OEBPS/images/img\(i).png", png, .none))
        }

        for (path, data, method) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count), compressionMethod: method) { pos, size in
                let start = Int(pos)
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        return url
    }

    private static func makeSolidPNG(width: Int, height: Int, shade: CGFloat) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw LibraryError.persistenceFailed("Failed to create CGContext")
        }
        ctx.setFillColor(red: shade, green: 0.5, blue: 1.0 - shade, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else {
            throw LibraryError.persistenceFailed("Failed to create CGImage")
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw LibraryError.persistenceFailed("Failed to create CGImageDestination")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw LibraryError.persistenceFailed("Failed to finalize PNG")
        }
        return data as Data
    }
}
