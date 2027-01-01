import Foundation
import Observation

public enum PlaybackState: Equatable, Sendable {
    case idle
    case loadingModel
    case playing
    case paused
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .loadingModel, .playing, .paused: true
        case .idle, .failed: false
        }
    }
}

@Observable
@MainActor
public final class PlaybackController {
    public nonisolated static let minPlaybackRate: Float = 0.75
    public nonisolated static let maxPlaybackRate: Float = 2.0
    public nonisolated static let defaultPlaybackRate: Float = 1.0
    public nonisolated static let playbackRateDefaultsKey = "com.magpie.playback.rate"

    public private(set) var state: PlaybackState = .idle
    public private(set) var activeBookID: UUID?
    public private(set) var activePosition: ReadingPosition?
    public private(set) var activeSentenceRange: Range<Int>?
    public private(set) var activeSentenceText: String?
    public private(set) var activeSentenceIndex: Int = 0
    public private(set) var activeComputeBackend: TTSComputeBackend?
    public private(set) var lastChapterError: String?
    public var playbackRate: Float = PlaybackController.defaultPlaybackRate {
        didSet {
            let clamped = Self.clampRate(playbackRate)
            if playbackRate != clamped {
                playbackRate = clamped
                return
            }
            userDefaults.set(clamped, forKey: Self.playbackRateDefaultsKey)
        }
    }

    internal typealias ChapterLoader = @MainActor (UUID, Int) async throws -> ChapterContent

    private let library: LibraryStore
    private let models: ModelRegistryStore
    private let audioOutput: any AudioOutput
    private let synthesizerFactory: @Sendable (TTSRuntimeKind) -> any TTSSynthesizer
    private let chunker: SentenceChunker
    private let userDefaults: UserDefaults
    private let chapterLoader: ChapterLoader

    private var activeSynthesizer: (any TTSSynthesizer)?
    private var loadedModelID: String?
    private var playbackTask: Task<Void, Never>?
    private var needsRestartOnResume = false
    private var generation: UInt64 = 0
    private var inFlightLoad: InFlightLoad?

    private var chapterSentenceCache: [ChapterCacheKey: CachedChapterSentences] = [:]
    private var chapterSentenceCacheOrder: [ChapterCacheKey] = []
    private static let maxCachedSentenceChapters = 4

    @MainActor
    private final class InFlightLoad {
        let modelID: String
        let task: Task<any TTSSynthesizer, Error>
        var isCancelledByController = false
        var didHandleResult = false

        init(modelID: String, task: Task<any TTSSynthesizer, Error>) {
            self.modelID = modelID
            self.task = task
        }
    }

    private struct ChapterCacheKey: Hashable {
        let bookID: UUID
        let chapterIndex: Int
    }

    private struct CachedChapterSentences: Sendable {
        let paragraphCount: Int
        let sentences: [QueuedSentence]
    }

    private struct SentenceCursor: Equatable, Sendable {
        var chapterIndex: Int
        var paragraphIndex: Int
        var sentenceIndex: Int
    }

    private struct QueuedSentence: Sendable {
        let cursor: SentenceCursor
        let span: SentenceSpan
    }

    public convenience init(
        library: LibraryStore,
        models: ModelRegistryStore,
        audioOutput: any AudioOutput = AVAudioEngineOutput(),
        synthesizerFactory: @escaping @Sendable (TTSRuntimeKind) -> any TTSSynthesizer = DefaultSynthesizerFactory.make,
        chunker: SentenceChunker = SentenceChunker(),
        userDefaults: UserDefaults = .standard
    ) {
        self.init(
            library: library,
            models: models,
            audioOutput: audioOutput,
            synthesizerFactory: synthesizerFactory,
            chunker: chunker,
            userDefaults: userDefaults,
            chapterLoader: { bookID, chapterIndex in
                try await library.loadChapter(bookID: bookID, chapterIndex: chapterIndex)
            }
        )
    }

    internal init(
        library: LibraryStore,
        models: ModelRegistryStore,
        audioOutput: any AudioOutput = AVAudioEngineOutput(),
        synthesizerFactory: @escaping @Sendable (TTSRuntimeKind) -> any TTSSynthesizer = DefaultSynthesizerFactory.make,
        chunker: SentenceChunker = SentenceChunker(),
        userDefaults: UserDefaults = .standard,
        chapterLoader: @escaping ChapterLoader
    ) {
        self.library = library
        self.models = models
        self.audioOutput = audioOutput
        self.synthesizerFactory = synthesizerFactory
        self.chunker = chunker
        self.userDefaults = userDefaults
        self.chapterLoader = chapterLoader

        if userDefaults.object(forKey: Self.playbackRateDefaultsKey) != nil {
            self.playbackRate = Self.clampRate(userDefaults.float(forKey: Self.playbackRateDefaultsKey))
        } else {
            self.playbackRate = Self.defaultPlaybackRate
        }
    }

    public func play(bookID: UUID, from position: ReadingPosition, sentenceIndex: Int = 0) async {
        generation &+= 1
        let expectedGeneration = generation

        await cancelAndDrainPlaybackTask()
        guard generation == expectedGeneration else { return }

        let book = library.book(for: bookID)
        let sanitized = sanitizedPosition(position, for: book)
        let safeSentenceIndex = max(sentenceIndex, 0)

        needsRestartOnResume = false
        lastChapterError = nil
        activeBookID = bookID
        activePosition = sanitized
        activeSentenceIndex = safeSentenceIndex
        state = .loadingModel

        do {
            let synthesizer = try await ensureLoadedSynthesizer(expectedGeneration: expectedGeneration)
            guard generation == expectedGeneration else { return }
            let language = library.book(for: bookID)?.language
            startPlaybackLoop(
                bookID: bookID,
                start: SentenceCursor(
                    chapterIndex: sanitized.chapterIndex,
                    paragraphIndex: sanitized.paragraphIndex,
                    sentenceIndex: safeSentenceIndex
                ),
                synthesizer: synthesizer,
                language: language,
                generation: expectedGeneration
            )
        } catch is CancellationError {
            guard generation == expectedGeneration else { return }
            state = .idle
        } catch {
            guard generation == expectedGeneration else { return }
            state = .failed(error.localizedDescription)
        }
    }

    public func pause() async {
        guard state == .playing else { return }
        state = .paused
        await audioOutput.pause()
        await library.flushPendingSaves()
    }

    public func resume() async {
        guard state == .paused else { return }
        if needsRestartOnResume, let bookID = activeBookID, let position = activePosition {
            needsRestartOnResume = false
            await play(bookID: bookID, from: position, sentenceIndex: activeSentenceIndex)
            return
        }
        let expectedGeneration = generation
        state = .playing
        do {
            try await audioOutput.resume()
        } catch {
            guard generation == expectedGeneration else { return }
            await cancelAndDrainPlaybackTask()
            guard generation == expectedGeneration else { return }
            state = .failed(error.localizedDescription)
        }
    }

    public func togglePlayPause(bookID: UUID, fallbackPosition: ReadingPosition) async {
        if activeBookID != bookID {
            await play(bookID: bookID, from: fallbackPosition, sentenceIndex: 0)
            return
        }

        switch state {
        case .playing:
            await pause()
        case .paused:
            await resume()
        case .idle, .failed:
            let start = activePosition ?? fallbackPosition
            await play(bookID: bookID, from: start, sentenceIndex: activeSentenceIndex)
        case .loadingModel:
            break
        }
    }

    public func stop() async {
        generation &+= 1
        let expectedGeneration = generation
        cancelInFlightLoad()
        await cancelAndDrainPlaybackTask()
        guard generation == expectedGeneration else { return }
        needsRestartOnResume = false
        state = .idle
        activeSentenceRange = nil
        activeSentenceText = nil
        activeSentenceIndex = 0
        await library.flushPendingSaves()
    }

    public func skipNextSentence() async {
        guard let bookID = activeBookID, let position = activePosition else { return }
        let expectedGeneration = generation
        let next = await adjacentCursor(
            bookID: bookID,
            from: SentenceCursor(
                chapterIndex: position.chapterIndex,
                paragraphIndex: position.paragraphIndex,
                sentenceIndex: activeSentenceIndex
            ),
            delta: 1
        )
        guard generation == expectedGeneration else { return }
        guard let next else {
            await stop()
            return
        }
        await play(
            bookID: bookID,
            from: ReadingPosition(chapterIndex: next.chapterIndex, paragraphIndex: next.paragraphIndex),
            sentenceIndex: next.sentenceIndex
        )
    }

    public func skipPreviousSentence() async {
        guard let bookID = activeBookID, let position = activePosition else { return }
        let expectedGeneration = generation
        let prev = await adjacentCursor(
            bookID: bookID,
            from: SentenceCursor(
                chapterIndex: position.chapterIndex,
                paragraphIndex: position.paragraphIndex,
                sentenceIndex: activeSentenceIndex
            ),
            delta: -1
        )
        guard generation == expectedGeneration else { return }
        guard let prev else {
            let safeChapter = sanitizedPosition(position, for: library.book(for: bookID)).chapterIndex
            await play(
                bookID: bookID,
                from: ReadingPosition(chapterIndex: safeChapter, paragraphIndex: 0),
                sentenceIndex: 0
            )
            return
        }
        await play(
            bookID: bookID,
            from: ReadingPosition(chapterIndex: prev.chapterIndex, paragraphIndex: prev.paragraphIndex),
            sentenceIndex: prev.sentenceIndex
        )
    }

    public func setRate(_ newRate: Float) async {
        let clamped = Self.clampRate(newRate)
        playbackRate = clamped
        userDefaults.set(clamped, forKey: Self.playbackRateDefaultsKey)
        await audioOutput.setRate(clamped)
    }

    public func selectVoice(_ voiceID: String?, language: String? = nil) async {
        let runtime = models.resolvedActiveModel().0.runtime
        models.setSelectedVoice(voiceID, for: runtime, language: language)
        switch state {
        case .playing:
            if let bookID = activeBookID, let position = activePosition {
                await play(bookID: bookID, from: position, sentenceIndex: activeSentenceIndex)
            }
        case .loadingModel:
            // Keep the single in-flight model load running; startPlaybackLoop reads
            // the newly selected voice from `models` before synthesizing sentence 0.
            break
        case .paused:
            // Discard buffered audio made with the old voice so resuming starts cleanly with the new one.
            generation &+= 1
            let expectedGeneration = generation
            await cancelAndDrainPlaybackTask()
            guard generation == expectedGeneration else { return }
            needsRestartOnResume = true
            state = .paused
        case .idle, .failed:
            break
        }
    }

    public func unloadEngine() async {
        generation &+= 1
        let expectedGeneration = generation
        cancelInFlightLoad()

        let synthToUnload = activeSynthesizer
        activeSynthesizer = nil
        loadedModelID = nil
        activeComputeBackend = nil

        await cancelAndDrainPlaybackTask()
        if generation == expectedGeneration {
            needsRestartOnResume = false
            state = .idle
            activeSentenceRange = nil
            activeSentenceText = nil
            activeSentenceIndex = 0
        }

        if let synthToUnload {
            await synthToUnload.unload()
        }
        chapterSentenceCache.removeAll()
        chapterSentenceCacheOrder.removeAll()
    }

    public func markModelNeedsReloadIfIdle() async {
        guard state == .idle else { return }
        await unloadEngine()
    }

    // MARK: - Synthesizer lifecycle (single-flight + generation guarded)

    private func cancelInFlightLoad() {
        if let load = inFlightLoad {
            load.isCancelledByController = true
            load.task.cancel()
            inFlightLoad = nil
        }
    }

    private func ensureLoadedSynthesizer(expectedGeneration: UInt64) async throws -> any TTSSynthesizer {
        guard generation == expectedGeneration else {
            throw CancellationError()
        }

        let (descriptor, modelDirectory) = models.resolvedActiveModel()
        if let existing = activeSynthesizer, loadedModelID == descriptor.id {
            return existing
        }

        if let existing = activeSynthesizer {
            activeSynthesizer = nil
            loadedModelID = nil
            activeComputeBackend = nil
            await existing.unload()
            guard generation == expectedGeneration else {
                throw CancellationError()
            }
        }

        let load: InFlightLoad
        if let current = inFlightLoad, current.modelID == descriptor.id, !current.isCancelledByController {
            load = current
        } else {
            cancelInFlightLoad()
            let synth = synthesizerFactory(descriptor.runtime)
            let task = Task<any TTSSynthesizer, Error> {
                try Task.checkCancellation()
                try await synth.load(modelDirectory: modelDirectory)
                if Task.isCancelled {
                    await synth.unload()
                    throw CancellationError()
                }
                return synth
            }
            let created = InFlightLoad(modelID: descriptor.id, task: task)
            inFlightLoad = created
            load = created
        }

        let synth: any TTSSynthesizer
        do {
            synth = try await load.task.value
        } catch {
            if inFlightLoad === load {
                inFlightLoad = nil
            }
            throw error
        }

        if load.isCancelledByController || Task.isCancelled {
            if !load.didHandleResult {
                load.didHandleResult = true
                await synth.unload()
            }
            throw CancellationError()
        }

        guard generation == expectedGeneration else {
            // If no newer caller is still sharing this InFlightLoad, release the orphaned synthesizer.
            if inFlightLoad !== load, !load.didHandleResult {
                load.didHandleResult = true
                await synth.unload()
            }
            throw CancellationError()
        }

        if !load.didHandleResult {
            load.didHandleResult = true
            if inFlightLoad === load {
                inFlightLoad = nil
            }
            activeSynthesizer = synth
            loadedModelID = load.modelID
        }

        let backend = await synth.currentComputeBackend()
        guard generation == expectedGeneration else {
            throw CancellationError()
        }
        activeComputeBackend = backend
        return synth
    }

    // MARK: - Playback loop

    private func startPlaybackLoop(
        bookID: UUID,
        start: SentenceCursor,
        synthesizer: any TTSSynthesizer,
        language: String?,
        generation expectedGeneration: UInt64
    ) {
        guard self.generation == expectedGeneration else { return }
        state = .playing
        let audio = self.audioOutput
        let fallbackLanguage = language

        playbackTask = Task { [weak self] in
            guard let self else { return }
            do {
                guard let book = self.library.book(for: bookID), book.totalChapters > 0 else {
                    if !Task.isCancelled && self.generation == expectedGeneration {
                        self.finishPlaybackCleanly()
                    }
                    return
                }

                let totalChapters = book.totalChapters
                let startChapter = min(max(start.chapterIndex, 0), totalChapters - 1)
                var playedAnySentence = false
                var firstLoadError: Error?

                for chapterIdx in startChapter..<totalChapters {
                    try Task.checkCancellation()
                    guard self.generation == expectedGeneration else { throw CancellationError() }

                    let cached: CachedChapterSentences
                    do {
                        cached = try await self.loadChapterSentences(bookID: bookID, chapterIndex: chapterIdx)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if Task.isCancelled || self.generation != expectedGeneration {
                            throw CancellationError()
                        }
                        if firstLoadError == nil {
                            firstLoadError = error
                        }
                        self.lastChapterError = error.localizedDescription
                        continue
                    }

                    guard self.generation == expectedGeneration else { throw CancellationError() }
                    guard !cached.sentences.isEmpty else { continue }

                    let startIndex: Int
                    if chapterIdx == startChapter {
                        guard let resolved = Self.startingSentenceIndex(
                            in: cached.sentences,
                            paragraphCount: cached.paragraphCount,
                            for: start
                        ) else {
                            continue
                        }
                        startIndex = resolved
                    } else {
                        startIndex = 0
                    }

                    var nextPrefetch: Task<[AudioChunk], Error>?
                    defer { nextPrefetch?.cancel() }

                    for idx in startIndex..<cached.sentences.count {
                        try Task.checkCancellation()
                        guard self.generation == expectedGeneration else { throw CancellationError() }

                        let item = cached.sentences[idx]
                        let backend = await synthesizer.currentComputeBackend()
                        try Task.checkCancellation()
                        guard self.generation == expectedGeneration else { throw CancellationError() }

                        let position = ReadingPosition(
                            chapterIndex: item.cursor.chapterIndex,
                            paragraphIndex: item.cursor.paragraphIndex
                        )
                        self.activePosition = position
                        self.activeSentenceIndex = item.cursor.sentenceIndex
                        self.activeSentenceRange = item.span.range
                        self.activeSentenceText = item.span.text
                        self.activeComputeBackend = backend
                        self.library.updatePosition(position, for: bookID)

                        let sentenceLanguage = TTSLanguageDetector.detect(text: item.span.text, hint: fallbackLanguage)
                        let activeVoiceID = self.models.selectedVoiceID(for: synthesizer.runtime, language: sentenceLanguage)
                            ?? self.models.selectedVoiceID(for: synthesizer.runtime, language: nil)

                        let currentChunks: [AudioChunk]
                        if let prefetch = nextPrefetch {
                            nextPrefetch = nil
                            currentChunks = try await prefetch.value
                        } else {
                            currentChunks = try await Self.collectChunks(
                                synthesizer: synthesizer,
                                text: item.span.text,
                                voiceID: activeVoiceID,
                                language: sentenceLanguage
                            )
                        }

                        try Task.checkCancellation()
                        guard self.generation == expectedGeneration else { throw CancellationError() }

                        // Bounded prefetch: synthesize at most sentence N+1 within the current chapter.
                        if idx + 1 < cached.sentences.count {
                            let nextText = cached.sentences[idx + 1].span.text
                            let nextLang = TTSLanguageDetector.detect(text: nextText, hint: fallbackLanguage)
                            let nextVoiceID = self.models.selectedVoiceID(for: synthesizer.runtime, language: nextLang)
                                ?? self.models.selectedVoiceID(for: synthesizer.runtime, language: nil)
                            nextPrefetch = Task {
                                try await Self.collectChunks(
                                    synthesizer: synthesizer,
                                    text: nextText,
                                    voiceID: nextVoiceID,
                                    language: nextLang
                                )
                            }
                        }

                        for chunk in currentChunks {
                            try Task.checkCancellation()
                            guard self.generation == expectedGeneration else { throw CancellationError() }
                            try await audio.play(chunk: chunk, rate: self.playbackRate)
                        }
                        playedAnySentence = true
                    }
                }

                if !Task.isCancelled && self.generation == expectedGeneration {
                    if !playedAnySentence, let error = firstLoadError {
                        self.state = .failed(error.localizedDescription)
                        self.activeSentenceRange = nil
                        self.activeSentenceText = nil
                        self.activeSentenceIndex = 0
                    } else {
                        await self.library.flushPendingSaves()
                        if !Task.isCancelled && self.generation == expectedGeneration {
                            self.finishPlaybackCleanly()
                        }
                    }
                }
            } catch is CancellationError {
                // Expected on stop/skip/superseded play.
            } catch {
                if !Task.isCancelled && self.generation == expectedGeneration {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func finishPlaybackCleanly() {
        state = .idle
        activeSentenceRange = nil
        activeSentenceText = nil
        activeSentenceIndex = 0
    }

    // MARK: - Lazy per-chapter loading & off-MainActor chunking

    private func loadChapterSentences(bookID: UUID, chapterIndex: Int) async throws -> CachedChapterSentences {
        let key = ChapterCacheKey(bookID: bookID, chapterIndex: chapterIndex)
        if let cached = chapterSentenceCache[key] {
            if let idx = chapterSentenceCacheOrder.firstIndex(of: key) {
                chapterSentenceCacheOrder.remove(at: idx)
            }
            chapterSentenceCacheOrder.append(key)
            return cached
        }

        let chapter = try await chapterLoader(bookID, chapterIndex)
        try Task.checkCancellation()
        let sentences = try await Self.chunkChapter(chapter, chunker: chunker)
        let cached = CachedChapterSentences(
            paragraphCount: chapter.paragraphs.count,
            sentences: sentences
        )

        chapterSentenceCache[key] = cached
        chapterSentenceCacheOrder.append(key)
        if chapterSentenceCacheOrder.count > Self.maxCachedSentenceChapters {
            let evicted = chapterSentenceCacheOrder.removeFirst()
            chapterSentenceCache.removeValue(forKey: evicted)
        }
        return cached
    }

    private nonisolated static func chunkChapter(
        _ chapter: ChapterContent,
        chunker: SentenceChunker
    ) async throws -> [QueuedSentence] {
        try await Task.detached(priority: .userInitiated) {
            var sentences: [QueuedSentence] = []
            for (paragraphIdx, paragraph) in chapter.paragraphs.enumerated() {
                try Task.checkCancellation()
                let spans = chunker.split(paragraph.text)
                for (sentenceIdx, span) in spans.enumerated() {
                    sentences.append(
                        QueuedSentence(
                            cursor: SentenceCursor(
                                chapterIndex: chapter.index,
                                paragraphIndex: paragraphIdx,
                                sentenceIndex: sentenceIdx
                            ),
                            span: span
                        )
                    )
                }
            }
            return sentences
        }.value
    }

    private func adjacentCursor(
        bookID: UUID,
        from current: SentenceCursor,
        delta: Int
    ) async -> SentenceCursor? {
        guard delta != 0, let book = library.book(for: bookID), book.totalChapters > 0 else {
            return nil
        }

        let chapterIdx = min(max(current.chapterIndex, 0), book.totalChapters - 1)
        let clampedCurrent = SentenceCursor(
            chapterIndex: chapterIdx,
            paragraphIndex: max(current.paragraphIndex, 0),
            sentenceIndex: max(current.sentenceIndex, 0)
        )

        if let currentChapter = try? await loadChapterSentences(bookID: bookID, chapterIndex: chapterIdx),
           !currentChapter.sentences.isEmpty {
            let currentIdx: Int
            if let exact = currentChapter.sentences.firstIndex(where: { $0.cursor == clampedCurrent }) {
                currentIdx = exact
            } else if let resolved = Self.startingSentenceIndex(
                in: currentChapter.sentences,
                paragraphCount: currentChapter.paragraphCount,
                for: clampedCurrent
            ) {
                currentIdx = resolved
            } else {
                currentIdx = currentChapter.sentences.count - 1
            }

            let target = currentIdx + delta
            if target >= 0 && target < currentChapter.sentences.count {
                return currentChapter.sentences[target].cursor
            }
        }

        if delta > 0 {
            guard chapterIdx + 1 < book.totalChapters else { return nil }
            for candidate in (chapterIdx + 1)..<book.totalChapters {
                if let nextChapter = try? await loadChapterSentences(bookID: bookID, chapterIndex: candidate),
                   let first = nextChapter.sentences.first {
                    return first.cursor
                }
            }
            return nil
        } else {
            guard chapterIdx > 0 else { return nil }
            for candidate in stride(from: chapterIdx - 1, through: 0, by: -1) {
                if let prevChapter = try? await loadChapterSentences(bookID: bookID, chapterIndex: candidate),
                   let last = prevChapter.sentences.last {
                    return last.cursor
                }
            }
            return nil
        }
    }

    // MARK: - Defensive position sanitization

    private func sanitizedPosition(_ position: ReadingPosition, for book: BookRecord?) -> ReadingPosition {
        let clampedChapter: Int
        if let book, book.totalChapters > 0 {
            clampedChapter = min(max(position.chapterIndex, 0), book.totalChapters - 1)
        } else {
            clampedChapter = max(position.chapterIndex, 0)
        }
        return ReadingPosition(
            chapterIndex: clampedChapter,
            paragraphIndex: max(position.paragraphIndex, 0),
            charOffset: max(position.charOffset, 0)
        )
    }

    private nonisolated static func startingSentenceIndex(
        in sentences: [QueuedSentence],
        paragraphCount: Int,
        for cursor: SentenceCursor
    ) -> Int? {
        guard !sentences.isEmpty else { return nil }
        guard paragraphCount > 0 else { return 0 }

        let safeParagraph = min(max(cursor.paragraphIndex, 0), paragraphCount - 1)
        let safeSentence = (cursor.paragraphIndex == safeParagraph) ? max(cursor.sentenceIndex, 0) : 0

        if let match = sentences.firstIndex(where: { item in
            item.cursor.paragraphIndex > safeParagraph
                || (item.cursor.paragraphIndex == safeParagraph && item.cursor.sentenceIndex >= safeSentence)
        }) {
            return match
        }
        return sentences.count - 1
    }

    private nonisolated static func clampRate(_ value: Float) -> Float {
        guard value.isFinite else { return defaultPlaybackRate }
        return min(max(value, minPlaybackRate), maxPlaybackRate)
    }

    private nonisolated static func collectChunks(
        synthesizer: any TTSSynthesizer,
        text: String,
        voiceID: String?,
        language: String?
    ) async throws -> [AudioChunk] {
        var chunks: [AudioChunk] = []
        var mergedSamples: [Float] = []
        var mergedTimings: [WordTiming] = []
        var mergedRate: Double?

        func flushMerged() {
            guard let rate = mergedRate, !mergedSamples.isEmpty else { return }
            chunks.append(AudioChunk(samples: mergedSamples, sampleRate: rate, wordTimings: mergedTimings))
            mergedSamples.removeAll(keepingCapacity: true)
            mergedTimings.removeAll(keepingCapacity: true)
            mergedRate = nil
        }

        for try await chunk in synthesizer.synthesizeStream(text: text, voiceID: voiceID, language: language) {
            try Task.checkCancellation()
            guard !chunk.samples.isEmpty else { continue }
            if let rate = mergedRate, rate != chunk.sampleRate {
                flushMerged()
            }
            mergedRate = chunk.sampleRate
            mergedSamples.append(contentsOf: chunk.samples)
            mergedTimings.append(contentsOf: chunk.wordTimings)
        }
        flushMerged()
        return chunks
    }

    private func cancelAndDrainPlaybackTask() async {
        let oldTask = playbackTask
        playbackTask = nil
        oldTask?.cancel()
        await audioOutput.stop()
        await oldTask?.value
    }
}
