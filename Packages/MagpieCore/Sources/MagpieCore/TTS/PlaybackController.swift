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
    public private(set) var state: PlaybackState = .idle
    public private(set) var activeBookID: UUID?
    public private(set) var activePosition: ReadingPosition?
    public private(set) var activeSentenceRange: Range<Int>?
    public private(set) var activeSentenceText: String?
    public private(set) var activeSentenceIndex: Int = 0
    public private(set) var activeComputeBackend: TTSComputeBackend?
    public var playbackRate: Float = 1.0

    private let library: LibraryStore
    private let models: ModelRegistryStore
    private let audioOutput: any AudioOutput
    private let synthesizerFactory: @Sendable (TTSRuntimeKind) -> any TTSSynthesizer
    private let chunker: SentenceChunker

    private var activeSynthesizer: (any TTSSynthesizer)?
    private var loadedModelID: String?
    private var playbackTask: Task<Void, Never>?
    private var needsRestartOnResume = false

    private struct SentenceCursor: Equatable {
        var chapterIndex: Int
        var paragraphIndex: Int
        var sentenceIndex: Int
    }

    public init(
        library: LibraryStore,
        models: ModelRegistryStore,
        audioOutput: any AudioOutput = AVAudioEngineOutput(),
        synthesizerFactory: @escaping @Sendable (TTSRuntimeKind) -> any TTSSynthesizer = DefaultSynthesizerFactory.make,
        chunker: SentenceChunker = SentenceChunker()
    ) {
        self.library = library
        self.models = models
        self.audioOutput = audioOutput
        self.synthesizerFactory = synthesizerFactory
        self.chunker = chunker
    }

    public func play(bookID: UUID, from position: ReadingPosition, sentenceIndex: Int = 0) async {
        await cancelAndDrainPlaybackTask()
        needsRestartOnResume = false

        activeBookID = bookID
        activePosition = position
        activeSentenceIndex = sentenceIndex
        state = .loadingModel

        do {
            let synthesizer = try await ensureLoadedSynthesizer()
            let language = library.book(for: bookID)?.language
            startPlaybackLoop(
                bookID: bookID,
                start: SentenceCursor(
                    chapterIndex: position.chapterIndex,
                    paragraphIndex: position.paragraphIndex,
                    sentenceIndex: sentenceIndex
                ),
                synthesizer: synthesizer,
                language: language
            )
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    public func pause() async {
        guard state == .playing else { return }
        state = .paused
        await audioOutput.pause()
    }

    public func resume() async {
        guard state == .paused else { return }
        if needsRestartOnResume, let bookID = activeBookID, let position = activePosition {
            needsRestartOnResume = false
            await play(bookID: bookID, from: position, sentenceIndex: activeSentenceIndex)
            return
        }
        state = .playing
        await audioOutput.resume()
    }

    public func togglePlayPause(bookID: UUID, fallbackPosition: ReadingPosition) async {
        switch state {
        case .playing:
            await pause()
        case .paused:
            await resume()
        case .idle, .failed:
            let start = (activeBookID == bookID ? activePosition : nil) ?? fallbackPosition
            await play(bookID: bookID, from: start, sentenceIndex: activeBookID == bookID ? activeSentenceIndex : 0)
        case .loadingModel:
            break
        }
    }

    public func stop() async {
        await cancelAndDrainPlaybackTask()
        needsRestartOnResume = false
        state = .idle
        activeSentenceRange = nil
        activeSentenceText = nil
        activeSentenceIndex = 0
    }

    public func skipNextSentence() async {
        guard let bookID = activeBookID, let position = activePosition else { return }
        guard let next = await adjacentCursor(
            bookID: bookID,
            from: SentenceCursor(
                chapterIndex: position.chapterIndex,
                paragraphIndex: position.paragraphIndex,
                sentenceIndex: activeSentenceIndex
            ),
            delta: 1
        ) else {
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
        guard let prev = await adjacentCursor(
            bookID: bookID,
            from: SentenceCursor(
                chapterIndex: position.chapterIndex,
                paragraphIndex: position.paragraphIndex,
                sentenceIndex: activeSentenceIndex
            ),
            delta: -1
        ) else {
            await play(
                bookID: bookID,
                from: ReadingPosition(chapterIndex: position.chapterIndex, paragraphIndex: 0),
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
        let clamped = min(max(newRate, 0.75), 2.0)
        playbackRate = clamped
        await audioOutput.setRate(clamped)
    }

    public func selectVoice(_ voiceID: String?, language: String? = nil) async {
        let runtime = models.resolvedActiveModel().0.runtime
        models.setSelectedVoice(voiceID, for: runtime, language: language)
        switch state {
        case .playing, .loadingModel:
            if let bookID = activeBookID, let position = activePosition {
                await play(bookID: bookID, from: position, sentenceIndex: activeSentenceIndex)
            }
        case .paused:
            // Discard buffered audio made with the old voice so resuming starts cleanly with the new one.
            await cancelAndDrainPlaybackTask()
            needsRestartOnResume = true
            state = .paused
        case .idle, .failed:
            break
        }
    }

    public func unloadEngine() async {
        await stop()
        if let synth = activeSynthesizer {
            await synth.unload()
        }
        activeSynthesizer = nil
        loadedModelID = nil
        activeComputeBackend = nil
    }

    public func markModelNeedsReloadIfIdle() async {
        guard state == .idle else { return }
        await unloadEngine()
    }

    // MARK: - Playback loop

    private func ensureLoadedSynthesizer() async throws -> any TTSSynthesizer {
        let (descriptor, modelDirectory) = models.resolvedActiveModel()
        if let existing = activeSynthesizer, loadedModelID == descriptor.id {
            return existing
        }
        if let existing = activeSynthesizer {
            await existing.unload()
        }
        let synth = synthesizerFactory(descriptor.runtime)
        try await synth.load(modelDirectory: modelDirectory)
        activeSynthesizer = synth
        loadedModelID = descriptor.id
        activeComputeBackend = await synth.currentComputeBackend()
        return synth
    }

    private func startPlaybackLoop(
        bookID: UUID,
        start: SentenceCursor,
        synthesizer: any TTSSynthesizer,
        language: String?
    ) {
        state = .playing
        let chunker = self.chunker
        let audio = self.audioOutput
        let fallbackLanguage = language

        playbackTask = Task { [weak self] in
            guard let self else { return }
            do {
                let items = try await self.collectQueue(bookID: bookID, from: start, chunker: chunker)
                var nextPrefetch: Task<[AudioChunk], Error>?
                defer { nextPrefetch?.cancel() }

                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()

                    let position = ReadingPosition(
                        chapterIndex: item.cursor.chapterIndex,
                        paragraphIndex: item.cursor.paragraphIndex
                    )
                    self.activePosition = position
                    self.activeSentenceIndex = item.cursor.sentenceIndex
                    self.activeSentenceRange = item.span.range
                    self.activeSentenceText = item.span.text
                    self.activeComputeBackend = await synthesizer.currentComputeBackend()
                    self.library.updatePosition(position, for: bookID)

                    let sentenceLanguage = TTSLanguageDetector.detect(text: item.span.text, hint: fallbackLanguage)
                    let activeVoiceID = self.models.selectedVoiceID(for: synthesizer.runtime, language: sentenceLanguage)
                        ?? self.models.selectedVoiceID(for: synthesizer.runtime, language: nil)

                    // Kick off synthesis of sentence N+1 while sentence N plays.
                    let currentChunks: [AudioChunk]
                    if let prefetch = nextPrefetch {
                        currentChunks = try await prefetch.value
                        nextPrefetch = nil
                    } else {
                        currentChunks = try await Self.collectChunks(
                            synthesizer: synthesizer,
                            text: item.span.text,
                            voiceID: activeVoiceID,
                            language: sentenceLanguage
                        )
                    }

                    if index + 1 < items.count {
                        let nextText = items[index + 1].span.text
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
                        try await audio.play(chunk: chunk, rate: self.playbackRate)
                    }
                }

                if !Task.isCancelled {
                    self.state = .idle
                    self.activeSentenceRange = nil
                    self.activeSentenceText = nil
                    self.activeSentenceIndex = 0
                }
            } catch is CancellationError {
                // Expected on stop/skip.
            } catch {
                if !Task.isCancelled {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    private struct QueuedSentence {
        let cursor: SentenceCursor
        let span: SentenceSpan
    }

    private func collectQueue(
        bookID: UUID,
        from start: SentenceCursor,
        chunker: SentenceChunker
    ) async throws -> [QueuedSentence] {
        guard let book = library.book(for: bookID) else { return [] }
        var queue: [QueuedSentence] = []

        for chapterIdx in start.chapterIndex..<book.totalChapters {
            let chapter = try await library.loadChapter(bookID: bookID, chapterIndex: chapterIdx)
            let startParagraph = (chapterIdx == start.chapterIndex) ? start.paragraphIndex : 0

            for paragraphIdx in startParagraph..<chapter.paragraphs.count {
                let spans = chunker.split(chapter.paragraphs[paragraphIdx].text)
                let startSentence = (chapterIdx == start.chapterIndex && paragraphIdx == start.paragraphIndex)
                    ? start.sentenceIndex
                    : 0
                guard startSentence < spans.count else { continue }
                for sentenceIdx in startSentence..<spans.count {
                    queue.append(
                        QueuedSentence(
                            cursor: SentenceCursor(
                                chapterIndex: chapterIdx,
                                paragraphIndex: paragraphIdx,
                                sentenceIndex: sentenceIdx
                            ),
                            span: spans[sentenceIdx]
                        )
                    )
                }
            }
        }

        return queue
    }

    private func adjacentCursor(
        bookID: UUID,
        from current: SentenceCursor,
        delta: Int
    ) async -> SentenceCursor? {
        guard let all = try? await collectQueue(
            bookID: bookID,
            from: SentenceCursor(chapterIndex: 0, paragraphIndex: 0, sentenceIndex: 0),
            chunker: chunker
        ) else {
            return nil
        }
        guard let idx = all.firstIndex(where: { $0.cursor == current }) else {
            return nil
        }
        let target = idx + delta
        guard target >= 0 && target < all.count else { return nil }
        return all[target].cursor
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
