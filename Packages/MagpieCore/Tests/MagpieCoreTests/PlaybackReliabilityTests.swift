import AVFoundation
import Foundation
import Synchronization
import Testing
import ZIPFoundation
@testable import MagpieCore

// MARK: - Test Doubles

private struct StubTestError: Error, LocalizedError, Equatable, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private final class ConfigurableMockSynthesizer: TTSSynthesizer {
    let runtime: TTSRuntimeKind = .system

    private struct State {
        var loadCount = 0
        var unloadCount = 0
        var synthesized: [(text: String, voiceID: String?, language: String?)] = []
        var loadContinuations: [CheckedContinuation<Void, Error>] = []
        var waitForManualLoadRelease = false
    }

    private let state = Mutex(State())

    init(waitForManualLoadRelease: Bool = false) {
        state.withLock { $0.waitForManualLoadRelease = waitForManualLoadRelease }
    }

    var loadCount: Int { state.withLock { $0.loadCount } }
    var unloadCount: Int { state.withLock { $0.unloadCount } }
    var synthesizedTexts: [String] { state.withLock { $0.synthesized.map(\.text) } }
    var synthesizedVoices: [String?] { state.withLock { $0.synthesized.map(\.voiceID) } }
    var pendingLoadCount: Int { state.withLock { $0.loadContinuations.count } }

    func releaseLoad(error: Error? = nil) {
        let continuations = state.withLock { s -> [CheckedContinuation<Void, Error>] in
            let pending = s.loadContinuations
            s.loadContinuations.removeAll()
            return pending
        }
        for continuation in continuations {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    func load(modelDirectory: URL?) async throws {
        let shouldWait = state.withLock { s -> Bool in
            s.loadCount += 1
            return s.waitForManualLoadRelease
        }
        guard shouldWait else { return }
        try await withCheckedThrowingContinuation { continuation in
            state.withLock { $0.loadContinuations.append(continuation) }
        }
    }

    func unload() async {
        state.withLock { $0.unloadCount += 1 }
    }

    func synthesizeStream(
        text: String,
        voiceID: String?,
        language: String?
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        state.withLock { $0.synthesized.append((text, voiceID, language)) }
        return AsyncThrowingStream { continuation in
            continuation.yield(AudioChunk(samples: [0.1, -0.1, 0.0], sampleRate: 24_000))
            continuation.finish()
        }
    }
}

private final class ControllableAudioOutput: AudioOutput {
    private struct State {
        var playedCount = 0
        var pauseCount = 0
        var resumeCount = 0
        var stopCount = 0
        var lastRate: Float = 1.0
        var resumeError: Error?
        var playDelayMs: Int = 5
        var blockOnPlay = false
        var activePlayContinuation: CheckedContinuation<Void, Error>?
    }

    private let state = Mutex(State())

    init(playDelayMs: Int = 5, blockOnPlay: Bool = false, resumeError: Error? = nil) {
        state.withLock {
            $0.playDelayMs = playDelayMs
            $0.blockOnPlay = blockOnPlay
            $0.resumeError = resumeError
        }
    }

    var playedCount: Int { state.withLock { $0.playedCount } }
    var pauseCount: Int { state.withLock { $0.pauseCount } }
    var resumeCount: Int { state.withLock { $0.resumeCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }
    var lastRate: Float { state.withLock { $0.lastRate } }

    func setResumeError(_ error: Error?) {
        state.withLock { $0.resumeError = error }
    }

    func play(chunk: AudioChunk, rate: Float) async throws {
        try Task.checkCancellation()
        let (delayMs, block) = state.withLock { s -> (Int, Bool) in
            s.playedCount += 1
            s.lastRate = rate
            return (s.playDelayMs, s.blockOnPlay)
        }

        if block {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    state.withLock { s in
                        s.activePlayContinuation?.resume(throwing: CancellationError())
                        s.activePlayContinuation = continuation
                    }
                }
            } onCancel: {
                let pending = self.state.withLock { s -> CheckedContinuation<Void, Error>? in
                    let c = s.activePlayContinuation
                    s.activePlayContinuation = nil
                    return c
                }
                pending?.resume(throwing: CancellationError())
            }
        } else if delayMs > 0 {
            try await Task.sleep(for: .milliseconds(delayMs))
        }
    }

    func pause() async {
        state.withLock { $0.pauseCount += 1 }
    }

    func resume() async throws {
        let error = state.withLock { s -> Error? in
            s.resumeCount += 1
            return s.resumeError
        }
        if let error {
            let pending = state.withLock { s -> CheckedContinuation<Void, Error>? in
                let c = s.activePlayContinuation
                s.activePlayContinuation = nil
                return c
            }
            pending?.resume(throwing: error)
            throw error
        }
    }

    func stop() async {
        let pending = state.withLock { s -> CheckedContinuation<Void, Error>? in
            s.stopCount += 1
            let c = s.activePlayContinuation
            s.activePlayContinuation = nil
            return c
        }
        pending?.resume(throwing: CancellationError())
    }

    func setRate(_ rate: Float) async {
        state.withLock { $0.lastRate = rate }
    }
}

private final class RecordingSpeechDriver: SpeechSynthesizerDriver, @unchecked Sendable {
    private struct State {
        var writeCount = 0
        var stopCount = 0
        var writeOnMain = false
        var stopOnMain = false
        var events: [String] = []
    }

    private let state = Mutex(State())
    private let onWriteHook: (@Sendable () -> Void)?

    init(onWriteHook: (@Sendable () -> Void)? = nil) {
        self.onWriteHook = onWriteHook
    }

    var writeCount: Int { state.withLock { $0.writeCount } }
    var stopCount: Int { state.withLock { $0.stopCount } }
    var writeOnMain: Bool { state.withLock { $0.writeOnMain } }
    var stopOnMain: Bool { state.withLock { $0.stopOnMain } }
    var events: [String] { state.withLock { $0.events } }

    func write(
        utterance: AVSpeechUtterance,
        onBuffer: @escaping @Sendable (AVAudioBuffer) -> Void,
        onComplete: @escaping @Sendable () -> Void
    ) {
        let isMain = Thread.isMainThread
        state.withLock {
            $0.writeCount += 1
            $0.writeOnMain = isMain
            $0.events.append("write")
        }
        onWriteHook?()
    }

    func stopSpeaking() {
        let isMain = Thread.isMainThread
        state.withLock {
            $0.stopCount += 1
            $0.stopOnMain = isMain
            $0.events.append("stop")
        }
    }
}

// MARK: - Helpers

private func makeMultiChapterEPUB(
    in directory: URL,
    filename: String,
    title: String,
    chapterCount: Int
) throws -> URL {
    let url = directory.appendingPathComponent(filename)
    var manifestItems: [String] = []
    var spineItems: [String] = []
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
    ]

    for i in 0..<chapterCount {
        manifestItems.append("<item id=\"ch\(i)\" href=\"text/ch\(i).xhtml\" media-type=\"application/xhtml+xml\"/>")
        spineItems.append("<itemref idref=\"ch\(i)\"/>")
        let html = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <body>
            <h1>Chapter \(i)</h1>
            <p>Chapter \(i) sentence one. Chapter \(i) sentence two.</p>
          </body>
        </html>
        """
        entries.append(("OEBPS/text/ch\(i).xhtml", Data(html.utf8), .deflate))
    }

    let opf = """
    <?xml version="1.0" encoding="UTF-8"?>
    <package version="3.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid">
      <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
        <dc:title>\(title)</dc:title>
        <dc:creator>Test Author</dc:creator>
        <dc:language>en-US</dc:language>
      </metadata>
      <manifest>
        \(manifestItems.joined(separator: "\n"))
      </manifest>
      <spine>
        \(spineItems.joined(separator: "\n"))
      </spine>
    </package>
    """
    entries.append(("OEBPS/content.opf", Data(opf.utf8), .deflate))

    let archive = try Archive(url: url, accessMode: .create)
    for (path, data, method) in entries {
        try archive.addEntry(
            with: path,
            type: .file,
            uncompressedSize: Int64(data.count),
            compressionMethod: method
        ) { position, size in
            let start = Int(position)
            let end = min(start + size, data.count)
            return data.subdata(in: start..<end)
        }
    }
    return url
}

private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = "com.magpie.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    return (defaults, suiteName)
}

@MainActor
private func waitUntil(
    timeoutMs: Int = 2_000,
    condition: @MainActor () -> Bool
) async -> Bool {
    let steps = max(timeoutMs / 10, 1)
    for _ in 0..<steps {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

// MARK: - Reliability & Regression Tests

@Suite("Playback & Audio Reliability")
@MainActor
struct PlaybackReliabilityTests {

    // MARK: H6 - Lazy per-chapter loading, fast skip, corrupted chapter resilience

    @Test func lazyPerChapterLoadingDoesNotLoadLaterChaptersOnStart() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h6-lazy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try makeMultiChapterEPUB(in: dir, filename: "four.epub", title: "Four Chapters", chapterCount: 4)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var loadedChapters: [Int] = []
        let audio = ControllableAudioOutput(blockOnPlay: true)
        let synth = ConfigurableMockSynthesizer()
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in synth },
            userDefaults: defaults,
            chapterLoader: { bookID, chapterIndex in
                loadedChapters.append(chapterIndex)
                return try await library.loadChapter(bookID: bookID, chapterIndex: chapterIndex)
            }
        )

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        let started = await waitUntil { audio.playedCount >= 1 }
        #expect(started)
        #expect(loadedChapters == [0])

        await controller.stop()
    }

    @Test func skipSentenceUsesCurrentChapterAndLoadsAdjacentOnBoundaryOnly() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h6-skip")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try makeMultiChapterEPUB(in: dir, filename: "five.epub", title: "Five Chapters", chapterCount: 5)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var loadedChapters: [Int] = []
        let audio = ControllableAudioOutput(blockOnPlay: true)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults,
            chapterLoader: { bookID, chapterIndex in
                loadedChapters.append(chapterIndex)
                return try await library.loadChapter(bookID: bookID, chapterIndex: chapterIndex)
            }
        )

        // Start in chapter 2, paragraph 0 ("Chapter 2").
        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 2, paragraphIndex: 0))
        #expect(await waitUntil { audio.playedCount >= 1 })
        #expect(loadedChapters == [2])

        // Skip within chapter 2 -> chapter 0, 1, 3, 4 must NEVER be loaded.
        await controller.skipNextSentence()
        #expect(controller.activePosition == ReadingPosition(chapterIndex: 2, paragraphIndex: 1))
        #expect(controller.activeSentenceIndex == 0)
        #expect(loadedChapters == [2])

        // Skip to sentence 1 of paragraph 1 in chapter 2 -> still only chapter 2!
        await controller.skipNextSentence()
        #expect(controller.activePosition == ReadingPosition(chapterIndex: 2, paragraphIndex: 1))
        #expect(controller.activeSentenceIndex == 1)
        #expect(loadedChapters == [2])

        // Skip across boundary to chapter 3 -> only chapter 3 loaded on demand; chapters 0 and 1 untouched.
        await controller.skipNextSentence()
        #expect(controller.activePosition == ReadingPosition(chapterIndex: 3, paragraphIndex: 0))
        #expect(loadedChapters == [2, 3])
        #expect(!loadedChapters.contains(0))
        #expect(!loadedChapters.contains(1))

        // Skip backward from start of chapter 3 -> returns to end of cached chapter 2 without reloading.
        await controller.skipPreviousSentence()
        #expect(controller.activePosition == ReadingPosition(chapterIndex: 2, paragraphIndex: 1))
        #expect(controller.activeSentenceIndex == 1)
        #expect(loadedChapters == [2, 3])

        await controller.stop()
    }

    @Test func brokenLaterChapterDoesNotBlockChapterZeroAndSkipsGracefully() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h6-broken")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try makeMultiChapterEPUB(in: dir, filename: "three.epub", title: "Three Chapters", chapterCount: 3)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let synth = ConfigurableMockSynthesizer()
        let audio = ControllableAudioOutput(playDelayMs: 2)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in synth },
            userDefaults: defaults,
            chapterLoader: { bookID, chapterIndex in
                if chapterIndex == 1 {
                    throw EPUBError.missingChapter("OEBPS/text/ch1.xhtml")
                }
                return try await library.loadChapter(bookID: bookID, chapterIndex: chapterIndex)
            }
        )

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        let finished = await waitUntil { controller.state == .idle }
        #expect(finished)
        #expect(controller.lastChapterError != nil)

        let spoken = synth.synthesizedTexts
        #expect(spoken.contains { $0.contains("Chapter 0") })
        #expect(!spoken.contains { $0.contains("Chapter 1") })
        #expect(spoken.contains { $0.contains("Chapter 2") })
    }

    @Test func failsWhenAllChaptersAreUnreadable() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h6-allbroken")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try makeMultiChapterEPUB(in: dir, filename: "two.epub", title: "Broken Book", chapterCount: 2)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(playDelayMs: 2),
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults,
            chapterLoader: { _, chapterIndex in
                throw EPUBError.missingChapter("chapter-\(chapterIndex)")
            }
        )

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        let failed = await waitUntil {
            if case .failed = controller.state { return true }
            return false
        }
        #expect(failed)
    }

    // MARK: H7 - Re-entrancy races during slow model load

    @Test func stopDuringSlowModelLoadNeverRevivesPlayback() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h7-stop")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let synth = ConfigurableMockSynthesizer(waitForManualLoadRelease: true)
        let audio = ControllableAudioOutput(playDelayMs: 2)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in synth },
            userDefaults: defaults
        )

        let playTask = Task {
            await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        }
        #expect(await waitUntil { controller.state == .loadingModel && synth.pendingLoadCount == 1 })

        await controller.stop()
        #expect(controller.state == .idle)

        // Now complete the slow model load after stop().
        synth.releaseLoad()
        await playTask.value
        try? await Task.sleep(for: .milliseconds(30))

        #expect(controller.state == .idle)
        #expect(synth.loadCount == 1)
        #expect(synth.unloadCount == 1)
        #expect(synth.synthesizedTexts.isEmpty)
        #expect(audio.playedCount == 0)
    }

    @Test func unloadEngineDuringSlowModelLoadDiscardsStaleSynthesizer() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h7-unload")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstSynth = ConfigurableMockSynthesizer(waitForManualLoadRelease: true)
        let secondSynth = ConfigurableMockSynthesizer(waitForManualLoadRelease: false)
        let created = Mutex(0)
        let audio = ControllableAudioOutput(playDelayMs: 2)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in
                let index = created.withLock { c -> Int in
                    c += 1
                    return c
                }
                return index == 1 ? firstSynth : secondSynth
            },
            userDefaults: defaults
        )

        let playTask = Task {
            await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        }
        #expect(await waitUntil { controller.state == .loadingModel && firstSynth.pendingLoadCount == 1 })

        await controller.unloadEngine()
        #expect(controller.state == .idle)

        firstSynth.releaseLoad()
        await playTask.value
        try? await Task.sleep(for: .milliseconds(30))

        #expect(controller.state == .idle)
        #expect(firstSynth.unloadCount == 1)
        #expect(firstSynth.synthesizedTexts.isEmpty)

        // Subsequent play must create and use a fresh synthesizer cleanly.
        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 1, paragraphIndex: 1))
        #expect(await waitUntil { controller.state == .idle })
        #expect(secondSynth.loadCount == 1)
        #expect(!secondSynth.synthesizedTexts.isEmpty)
    }

    @Test func selectVoiceDuringLoadingModelDoesNotDoubleLoadAndUsesUpdatedVoice() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h7-voice")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let synth = ConfigurableMockSynthesizer(waitForManualLoadRelease: true)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(playDelayMs: 2),
            synthesizerFactory: { _ in synth },
            userDefaults: defaults
        )

        await controller.selectVoice("voice.initial", language: "zh")

        let playTask = Task {
            await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 1))
        }
        #expect(await waitUntil { controller.state == .loadingModel && synth.pendingLoadCount == 1 })

        // Select a new voice twice while model is still loading.
        await controller.selectVoice("voice.mid", language: "zh")
        await controller.selectVoice("voice.final", language: "zh")

        #expect(synth.loadCount == 1)
        #expect(controller.state == .loadingModel)

        synth.releaseLoad()
        await playTask.value
        #expect(await waitUntil { controller.state == .idle })

        #expect(synth.loadCount == 1)
        let voices = synth.synthesizedVoices
        #expect(!voices.isEmpty)
        #expect(voices.contains("voice.final"))
        #expect(!voices.contains("voice.initial"))
    }

    @Test func concurrentPlayDuringSlowModelLoadReusesSingleFlightLoadAndPlaysLatestBook() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h7-concurrent-play")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubA = try makeMultiChapterEPUB(in: dir, filename: "first.epub", title: "First Book", chapterCount: 1)
        let epubB = try makeMultiChapterEPUB(in: dir, filename: "second.epub", title: "Second Book", chapterCount: 1)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let bookA = try await library.importBook(from: epubA)
        let bookB = try await library.importBook(from: epubB)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let synth = ConfigurableMockSynthesizer(waitForManualLoadRelease: true)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(blockOnPlay: true),
            synthesizerFactory: { _ in synth },
            userDefaults: defaults
        )

        let playA = Task {
            await controller.play(bookID: bookA.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        }
        #expect(await waitUntil { controller.state == .loadingModel && synth.pendingLoadCount == 1 })

        let playB = Task {
            await controller.play(bookID: bookB.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        }
        #expect(await waitUntil { controller.activeBookID == bookB.id })
        #expect(synth.loadCount == 1)

        synth.releaseLoad()
        await playA.value
        await playB.value

        #expect(synth.loadCount == 1)
        #expect(synth.unloadCount == 0)
        #expect(controller.state == .playing)
        #expect(controller.activeBookID == bookB.id)

        await controller.stop()
    }

    // MARK: M9 - Out-of-bounds / negative ReadingPosition defensive clamping

    @Test func negativeAndOutOfBoundsReadingPositionsDoNotCrash() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-m9-bounds")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let synth = ConfigurableMockSynthesizer()
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(playDelayMs: 2),
            synthesizerFactory: { _ in synth },
            userDefaults: defaults
        )

        // Negative chapter, paragraph, charOffset, and sentenceIndex.
        await controller.play(
            bookID: book.id,
            from: ReadingPosition(chapterIndex: -10, paragraphIndex: -5, charOffset: -100),
            sentenceIndex: -3
        )
        #expect(await waitUntil { controller.state == .idle })
        #expect(!synth.synthesizedTexts.isEmpty)

        // Far out-of-bounds chapter, paragraph, charOffset, and sentenceIndex.
        await controller.play(
            bookID: book.id,
            from: ReadingPosition(chapterIndex: 999, paragraphIndex: 999, charOffset: 99_999),
            sentenceIndex: 999
        )
        #expect(await waitUntil { controller.state == .idle })
        #expect(controller.activePosition?.chapterIndex == book.totalChapters - 1)
    }

    // MARK: M10 - AudioOutput error propagation, config change, SystemTTS cancel race

    @Test func resumeFailureTransitionsControllerToFailedCleanly() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-m10-resume")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epub = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: epub)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let audio = ControllableAudioOutput(
            blockOnPlay: true,
            resumeError: StubTestError(message: "Audio engine failed to restart")
        )
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults
        )

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        #expect(await waitUntil { audio.playedCount >= 1 })

        await controller.pause()
        #expect(controller.state == .paused)

        await controller.resume()
        guard case .failed(let message) = controller.state else {
            Issue.record("Expected failed state after resume error, got \(controller.state)")
            return
        }
        #expect(message.contains("Audio engine failed to restart"))
    }

    @Test func avAudioEngineOutputConfigurationChangeFailsPendingContinuationInsteadOfHanging() async throws {
        let center = NotificationCenter()
        let output = AVAudioEngineOutput(notificationCenter: center)
        let registered = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let isRegistered = Mutex(false)

        let pendingTask = Task {
            try await output.awaitPendingContinuationForTesting {
                let continuation = registered.withLock { c -> CheckedContinuation<Void, Never>? in
                    isRegistered.withLock { $0 = true }
                    let existing = c
                    c = nil
                    return existing
                }
                continuation?.resume()
            }
        }

        if !isRegistered.withLock({ $0 }) {
            await withCheckedContinuation { continuation in
                registered.withLock { c in
                    if isRegistered.withLock({ $0 }) {
                        continuation.resume()
                    } else {
                        c = continuation
                    }
                }
            }
        }

        center.post(name: .AVAudioEngineConfigurationChange, object: output.observedEngine)

        await #expect(throws: AudioOutputError.engineConfigurationChanged) {
            try await pendingTask.value
        }
    }

    @Test func systemTTSSynthesizerCancelBeforeWriteNeverInvokesWrite() async throws {
        let driver = RecordingSpeechDriver()
        let synth = SystemTTSSynthesizer(driverFactory: { driver })

        // Create and drop the stream synchronously on the main actor before the queued startOnMain runs.
        // Dropping the stream triggers onTermination -> session.cancel() immediately.
        do {
            let stream = synth.synthesizeStream(text: "Hello world.", voiceID: nil, language: "en-US")
            _ = stream.makeAsyncIterator()
        }

        // Flush main queue so any queued startOnMain / cancelOnMain blocks have executed.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        #expect(driver.writeCount == 0)
        #expect(driver.stopCount == 0)
    }

    @Test func systemTTSSynthesizerCancelMidStartBeforeWriteNeverInvokesWrite() async throws {
        let driver = RecordingSpeechDriver()
        let streamHolder = Mutex<AsyncThrowingStream<AudioChunk, Error>?>(nil)
        let synth = SystemTTSSynthesizer(driverFactory: {
            // Simulate cancellation firing right after driver creation and right before write().
            streamHolder.withLock { $0 = nil }
            return driver
        })

        streamHolder.withLock {
            $0 = synth.synthesizeStream(text: "Hello world.", voiceID: nil, language: "en-US")
        }

        // Flush main queue so startOnMain runs and sees the cancellation before calling write().
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        #expect(driver.writeCount == 0)
        #expect(driver.stopCount == 0)
    }

    @Test func systemTTSSynthesizerCancelAfterWriteStopsOnMainQueueInOrder() async throws {
        let wroteSignal = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let driver = RecordingSpeechDriver(onWriteHook: {
            let cont = wroteSignal.withLock { c -> CheckedContinuation<Void, Never>? in
                let existing = c
                c = nil
                return existing
            }
            cont?.resume()
        })
        let synth = SystemTTSSynthesizer(driverFactory: { driver })

        let stream = synth.synthesizeStream(text: "Hello world.", voiceID: nil, language: "en-US")
        let consumer = Task {
            for try await _ in stream {}
        }

        // Wait until write() has actually been invoked on the main queue.
        if driver.writeCount == 0 {
            await withCheckedContinuation { continuation in
                let alreadyWrote = driver.writeCount > 0
                if alreadyWrote {
                    continuation.resume()
                } else {
                    wroteSignal.withLock { $0 = continuation }
                }
            }
        }

        consumer.cancel()
        _ = try? await consumer.value

        // Flush main queue so cancelOnMain finishes.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }

        #expect(driver.writeCount == 1)
        #expect(driver.stopCount == 1)
        #expect(driver.writeOnMain == true)
        #expect(driver.stopOnMain == true)
        #expect(driver.events == ["write", "stop"])
    }

    // MARK: M11 - Cross-book togglePlayPause

    @Test func togglePlayPauseSwitchesToRequestedBookWhenAnotherBookIsActive() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-m11-crossbook")
        defer { try? FileManager.default.removeItem(at: dir) }

        let epubA = try makeMultiChapterEPUB(in: dir, filename: "bookA.epub", title: "Book A", chapterCount: 2)
        let epubB = try makeMultiChapterEPUB(in: dir, filename: "bookB.epub", title: "Book B", chapterCount: 2)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let bookA = try await library.importBook(from: epubA)
        let bookB = try await library.importBook(from: epubB)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let audio = ControllableAudioOutput(blockOnPlay: true)
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: audio,
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults
        )

        // Start playing Book A.
        let posA = ReadingPosition(chapterIndex: 0, paragraphIndex: 0)
        let posB = ReadingPosition(chapterIndex: 1, paragraphIndex: 0)
        await controller.togglePlayPause(bookID: bookA.id, fallbackPosition: posA)
        #expect(controller.state == .playing)
        #expect(controller.activeBookID == bookA.id)

        // While Book A is playing, toggling Book B must start Book B instead of pausing Book A.
        await controller.togglePlayPause(bookID: bookB.id, fallbackPosition: posB)
        #expect(controller.state == .playing)
        #expect(controller.activeBookID == bookB.id)
        #expect(controller.activePosition == posB)

        // Pause Book B, then toggle Book A -> must start Book A instead of resuming Book B.
        await controller.togglePlayPause(bookID: bookB.id, fallbackPosition: posB)
        #expect(controller.state == .paused)
        #expect(controller.activeBookID == bookB.id)

        await controller.togglePlayPause(bookID: bookA.id, fallbackPosition: posA)
        #expect(controller.state == .playing)
        #expect(controller.activeBookID == bookA.id)
        #expect(controller.activePosition == posA)

        await controller.stop()
    }

    // MARK: L3 - playbackRate persistence

    @Test func playbackRatePersistsAndClampsAcrossControllerInstances() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-l3-rate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("Models", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Default when UserDefaults has no stored rate.
        let controller1 = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(),
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults
        )
        #expect(controller1.playbackRate == 1.0)

        await controller1.setRate(1.5)
        #expect(controller1.playbackRate == 1.5)

        // New controller instance loads persisted rate.
        let controller2 = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(),
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults
        )
        #expect(controller2.playbackRate == 1.5)

        // Out-of-range values are clamped both on write and on load.
        await controller2.setRate(5.0)
        #expect(controller2.playbackRate == 2.0)

        defaults.set(Float(0.1), forKey: PlaybackController.playbackRateDefaultsKey)
        let controller3 = PlaybackController(
            library: library,
            models: models,
            audioOutput: ControllableAudioOutput(),
            synthesizerFactory: { _ in ConfigurableMockSynthesizer() },
            userDefaults: defaults
        )
        #expect(controller3.playbackRate == 0.75)

        await controller3.setRate(.nan)
        #expect(controller3.playbackRate == 1.0)
    }
}
