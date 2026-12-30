import Foundation
import Synchronization
import Testing
@testable import MagpieCore

private final class MockTTSSynthesizer: TTSSynthesizer {
    let runtime: TTSRuntimeKind = .system
    private let state = Mutex<(loaded: Int, unloaded: Int, texts: [String])>((0, 0, []))

    var loadCount: Int { state.withLock { $0.loaded } }
    var unloadCount: Int { state.withLock { $0.unloaded } }
    var synthesizedTexts: [String] { state.withLock { $0.texts } }

    func load(modelDirectory: URL?) async throws {
        state.withLock { $0.loaded += 1 }
    }

    func unload() async {
        state.withLock { $0.unloaded += 1 }
    }

    func synthesizeStream(
        text: String,
        voiceID: String?,
        language: String?
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        state.withLock { $0.texts.append(text) }
        return AsyncThrowingStream { continuation in
            continuation.yield(AudioChunk(samples: [0.1, -0.1, 0.0], sampleRate: 24_000))
            continuation.finish()
        }
    }
}

private final class MockAudioOutput: AudioOutput {
    private let state = Mutex<(played: Int, paused: Int, resumed: Int, stopped: Int, lastRate: Float)>((0, 0, 0, 0, 1.0))

    var playedCount: Int { state.withLock { $0.played } }
    var pauseCount: Int { state.withLock { $0.paused } }
    var resumeCount: Int { state.withLock { $0.resumed } }
    var stopCount: Int { state.withLock { $0.stopped } }
    var lastRate: Float { state.withLock { $0.lastRate } }

    func play(chunk: AudioChunk, rate: Float) async throws {
        try Task.checkCancellation()
        state.withLock {
            $0.played += 1
            $0.lastRate = rate
        }
        try await Task.sleep(for: .milliseconds(5))
    }

    func pause() async {
        state.withLock { $0.paused += 1 }
    }

    func resume() async {
        state.withLock { $0.resumed += 1 }
    }

    func stop() async {
        state.withLock { $0.stopped += 1 }
    }

    func setRate(_ rate: Float) async {
        state.withLock { $0.lastRate = rate }
    }
}

@Suite("PlaybackController")
@MainActor
struct PlaybackControllerTests {
    private static func waitUntilIdle(_ controller: PlaybackController) async {
        for _ in 0..<200 {
            if controller.state == .idle { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func playsThroughChaptersUpdatesProgressAndUnloadsOnModelChange() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-playback")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: sourceEPUB)

        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("ModelsRoot", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let mockSynth = MockTTSSynthesizer()
        let mockAudio = MockAudioOutput()
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: mockAudio,
            synthesizerFactory: { _ in mockSynth }
        )
        models.onWillInvalidateActiveModel = { _ in
            await controller.unloadEngine()
        }

        await controller.setRate(1.25)
        #expect(controller.playbackRate == 1.25)

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        await Self.waitUntilIdle(controller)

        #expect(controller.state == .idle)
        #expect(mockSynth.loadCount == 1)
        #expect(mockAudio.playedCount >= 5)
        #expect(mockAudio.lastRate == 1.25)

        let updatedBook = try #require(library.book(for: book.id))
        #expect(updatedBook.progress == 1.0)
        #expect(updatedBook.position.chapterIndex == 1)

        await controller.unloadEngine()
        #expect(mockSynth.unloadCount == 1)
    }

    @Test func supportsPauseResumeAndStop() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-playback-ctrl")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: sourceEPUB)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("ModelsRoot", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let mockAudio = MockAudioOutput()
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: mockAudio,
            synthesizerFactory: { _ in MockTTSSynthesizer() }
        )

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 0))
        #expect(controller.state == .playing)

        await controller.pause()
        #expect(controller.state == .paused)
        #expect(mockAudio.pauseCount == 1)

        await controller.resume()
        #expect(controller.state == .playing)
        #expect(mockAudio.resumeCount == 1)

        await controller.skipNextSentence()
        #expect(controller.state == .playing)

        await controller.stop()
        #expect(controller.state == .idle)
    }
}
