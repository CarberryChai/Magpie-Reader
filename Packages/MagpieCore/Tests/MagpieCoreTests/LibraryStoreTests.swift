import Foundation
import Testing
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

        // Advance to chapter 1 (second chapter), paragraph 1 (last paragraph overall -> 100%).
        store.updatePosition(ReadingPosition(chapterIndex: 1, paragraphIndex: 0), for: imported.id)
        let midBook = try #require(store.book(for: imported.id))
        #expect(midBook.progress == 0.75)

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

    @Test func computesMonotonicProgressAcrossChapters() {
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
    }

    @Test func skipsEmptyOpeningCoverChapterOnImport() async throws {
        let rootDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-library-cover")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let storageDir = rootDir.appendingPathComponent("Storage", isDirectory: true)
        let sourceEPUB = try TestEPUBFactory.makeCoverFirstAndEdgeCaseEPUB(in: rootDir)

        let store = LibraryStore(storageDirectory: storageDir)
        let imported = try await store.importBook(from: sourceEPUB)

        #expect(imported.chapterParagraphCounts[0] == 0)
        #expect(imported.firstReadableChapterIndex == 1)
        #expect(imported.position == ReadingPosition(chapterIndex: 1, paragraphIndex: 0))
        #expect(imported.progress == 0.0)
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
    }
}
