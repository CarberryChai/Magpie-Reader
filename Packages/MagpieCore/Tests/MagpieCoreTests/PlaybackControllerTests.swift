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

    func resume() async throws {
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
        let suiteName = "com.magpie.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: mockAudio,
            synthesizerFactory: { _ in mockSynth },
            userDefaults: defaults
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

    @Test func avAudioEngineOutputHandlesControlsBeforeGraphPreparation() async throws {
        let output = AVAudioEngineOutput()
        await output.pause()
        try await output.resume()
        await output.setRate(1.25)
        await output.stop()
    }

    @Test func avAudioEngineOutputRunsAudioWorkAtDefaultQoSFromUserInitiatedCaller() async throws {
        let output = AVAudioEngineOutput()
        let queueQoS = try await Task(priority: .userInitiated) {
            let qos = await output.runOnAudioQueue { qos_class_self() }
            await output.pause()
            try await output.resume()
            await output.setRate(1.2)
            await output.stop()
            return qos
        }.value
        #expect(queueQoS == QOS_CLASS_DEFAULT)
    }

    @Test func avAudioEngineOutputRespectsCancelledTask() async {
        let output = AVAudioEngineOutput()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await output.play(
                chunk: AudioChunk(samples: [0.0, 0.0], sampleRate: 24_000),
                rate: 1.0
            )
        }
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func coalescesTinyChunksPerSentence() async throws {
        final class MultiChunkSynthesizer: TTSSynthesizer {
            let runtime: TTSRuntimeKind = .system
            func load(modelDirectory: URL?) async throws {}
            func unload() async {}
            func synthesizeStream(text: String, voiceID: String?, language: String?) -> AsyncThrowingStream<AudioChunk, Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield(AudioChunk(samples: [0.1, 0.2], sampleRate: 22_050))
                    continuation.yield(AudioChunk(samples: [0.3, 0.4], sampleRate: 22_050))
                    continuation.yield(AudioChunk(samples: [0.5], sampleRate: 22_050))
                    continuation.finish()
                }
            }
        }

        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-coalesce")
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
            synthesizerFactory: { _ in MultiChunkSynthesizer() }
        )

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 1, paragraphIndex: 1))
        await Self.waitUntilIdle(controller)

        // Paragraph "Dr. Smith checked the clock. It was 3.14 seconds past noon." has 2 sentences;
        // 3 tiny chunks per sentence should coalesce into exactly 2 play calls (1 per sentence).
        #expect(mockAudio.playedCount == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func systemTTSSynthesizerProducesSamplesAndTerminates() async throws {
        let synth = SystemTTSSynthesizer()
        var totalSamples = 0
        var lastRate: Double = 0
        for try await chunk in synth.synthesizeStream(text: "Hello world.", voiceID: nil, language: "en-US") {
            totalSamples += chunk.samples.count
            lastRate = chunk.sampleRate
        }
        #expect(totalSamples > 0)
        #expect(lastRate > 0)
    }

    @Test func neuTTSRuntimeIsLinkedAndPresetVoicesExist() throws {
        #expect(NeuTTSSynthesizer.isRuntimeLinked == true)
        #expect(NeuTTSSynthesizer.runtimeVersion != nil)

        let catalog = NeuTTSVoiceCatalog.shared
        let zhVoice = try #require(catalog.voice(id: nil, forLanguage: "zh"))
        let enVoice = try #require(catalog.voice(id: nil, forLanguage: "en"))
        let jaVoice = try #require(catalog.voice(id: nil, forLanguage: "ja"))

        #expect(zhVoice.id == "lin")
        #expect(enVoice.id == "nora")
        #expect(jaVoice.id == "haruka")
        #expect(FileManager.default.fileExists(atPath: zhVoice.fileURL.path))
        #expect(FileManager.default.fileExists(atPath: enVoice.fileURL.path))
        #expect(FileManager.default.fileExists(atPath: jaVoice.fileURL.path))
        #expect(catalog.allVoiceOptions().count == 20)
    }

    @Test func persistsAndForwardsSelectedVoiceID() async throws {
        final class RecordingVoiceSynthesizer: TTSSynthesizer {
            let runtime: TTSRuntimeKind = .system
            let recorded = Mutex<[String?]>([])
            func load(modelDirectory: URL?) async throws {}
            func unload() async {}
            func synthesizeStream(text: String, voiceID: String?, language: String?) -> AsyncThrowingStream<AudioChunk, Error> {
                recorded.withLock { $0.append(voiceID) }
                return AsyncThrowingStream { continuation in
                    continuation.yield(AudioChunk(samples: [0.1, 0.2], sampleRate: 24_000))
                    continuation.finish()
                }
            }
        }

        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-voice-select")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: sourceEPUB)

        let modelsDir = dir.appendingPathComponent("ModelsRoot", isDirectory: true)
        let models = ModelRegistryStore(storageDirectory: modelsDir, tokenStore: InMemoryTokenStore())
        models.setSelectedVoice("jun", for: .neuTTS)
        #expect(models.selectedVoiceID(for: .neuTTS) == "jun")
        #expect(models.availableVoices(for: .neuTTS).count == 20)

        let synth = RecordingVoiceSynthesizer()
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: MockAudioOutput(),
            synthesizerFactory: { _ in synth }
        )

        await controller.selectVoice("custom.system.voice")
        #expect(models.selectedVoiceID(for: .system) == "custom.system.voice")

        let reloaded = ModelRegistryStore(storageDirectory: modelsDir, tokenStore: InMemoryTokenStore())
        #expect(reloaded.selectedVoiceID(for: .neuTTS) == "jun")
        #expect(reloaded.selectedVoiceID(for: .system) == "custom.system.voice")

        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 1, paragraphIndex: 1))
        await Self.waitUntilIdle(controller)
        let captured = synth.recorded.withLock { $0 }
        #expect(!captured.isEmpty)
        #expect(captured.allSatisfy { $0 == "custom.system.voice" })
    }

    @Test func filtersNeuTTSVoicesByLanguageAndSwitchesWhilePaused() async throws {
        final class RecordingVoiceSynthesizer: TTSSynthesizer {
            let runtime: TTSRuntimeKind = .system
            let recorded = Mutex<[String?]>([])
            func load(modelDirectory: URL?) async throws {}
            func unload() async {}
            func synthesizeStream(text: String, voiceID: String?, language: String?) -> AsyncThrowingStream<AudioChunk, Error> {
                recorded.withLock { $0.append(voiceID) }
                return AsyncThrowingStream { continuation in
                    continuation.yield(AudioChunk(samples: [0.1, 0.2], sampleRate: 24_000))
                    continuation.finish()
                }
            }
        }

        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-voice-filter")
        defer { try? FileManager.default.removeItem(at: dir) }

        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("ModelsRoot", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let zhVoices = models.availableVoices(for: .neuTTS, language: "zh-CN")
        #expect(zhVoices.map(\.id) == ["jun", "lin", "wei"])
        #expect(zhVoices.map(\.name) == ["Jun", "Lin", "Wei"])

        let enVoices = models.availableVoices(for: .neuTTS, language: "en-US")
        #expect(enVoices.map(\.id) == ["arthur", "nora"])

        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let library = LibraryStore(storageDirectory: dir.appendingPathComponent("Lib", isDirectory: true))
        let book = try await library.importBook(from: sourceEPUB)
        let synth = RecordingVoiceSynthesizer()
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: MockAudioOutput(),
            synthesizerFactory: { _ in synth }
        )

        // Start Chinese chapter with "lin", pause, switch to "wei", then resume.
        await controller.selectVoice("lin", language: "zh")
        await controller.play(bookID: book.id, from: ReadingPosition(chapterIndex: 0, paragraphIndex: 1))
        await controller.pause()
        #expect(controller.state == .paused)

        await controller.selectVoice("wei", language: "zh")
        #expect(controller.state == .paused)
        synth.recorded.withLock { $0.removeAll() }

        await controller.resume()
        await Self.waitUntilIdle(controller)

        let afterResume = synth.recorded.withLock { $0 }
        #expect(!afterResume.isEmpty)
        #expect(afterResume.contains("wei"))
        #expect(!afterResume.contains("lin"))
    }

    @Test func flushesDebouncedLibrarySavesOnPauseAndStop() async throws {
        final class HoldingAudioOutput: AudioOutput {
            func play(chunk: AudioChunk, rate: Float) async throws {
                try await Task.sleep(for: .seconds(30))
            }
            func pause() async {}
            func resume() async throws {}
            func stop() async {}
            func setRate(_ rate: Float) async {}
        }

        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-playback-flush")
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceEPUB = try TestEPUBFactory.makeSampleEPUB3(in: dir)
        let storageDir = dir.appendingPathComponent("Lib", isDirectory: true)
        let library = LibraryStore(
            storageDirectory: storageDir,
            positionSaveDebounceInterval: .seconds(60)
        )
        let book = try await library.importBook(from: sourceEPUB)
        let models = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("ModelsRoot", isDirectory: true),
            tokenStore: InMemoryTokenStore()
        )
        let controller = PlaybackController(
            library: library,
            models: models,
            audioOutput: HoldingAudioOutput(),
            synthesizerFactory: { _ in MockTTSSynthesizer() }
        )

        let targetPausePos = ReadingPosition(chapterIndex: 0, paragraphIndex: 1)
        await controller.play(bookID: book.id, from: targetPausePos)
        for _ in 0..<200 {
            if library.book(for: book.id)?.position == targetPausePos { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(library.book(for: book.id)?.position == targetPausePos)

        // Before pause, 60s debounce has not written the new position to disk yet.
        let beforePause = LibraryStore(storageDirectory: storageDir)
        #expect(beforePause.books[0].position == ReadingPosition(chapterIndex: 0, paragraphIndex: 0))

        await controller.pause()
        let afterPause = LibraryStore(storageDirectory: storageDir)
        #expect(afterPause.books[0].position == targetPausePos)

        let targetStopPos = ReadingPosition(chapterIndex: 1, paragraphIndex: 0)
        await controller.play(bookID: book.id, from: targetStopPos)
        for _ in 0..<200 {
            if library.book(for: book.id)?.position == targetStopPos { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(library.book(for: book.id)?.position == targetStopPos)

        let beforeStop = LibraryStore(storageDirectory: storageDir)
        #expect(beforeStop.books[0].position == targetPausePos)

        await controller.stop()
        let afterStop = LibraryStore(storageDirectory: storageDir)
        #expect(afterStop.books[0].position == targetStopPos)
    }
}
