import AVFoundation
import Foundation

public final class SystemTTSSynthesizer: TTSSynthesizer {
    public let runtime: TTSRuntimeKind = .system

    public init() {}

    public func load(modelDirectory: URL?) async throws {
        // Built-in AVSpeechSynthesizer needs no external weights.
    }

    public func unload() async {
        // Stateless per-utterance synthesizer; nothing persistent to release.
    }

    public func synthesizeStream(
        text: String,
        voiceID: String?,
        language: String?
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream { continuation in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continuation.finish()
                return
            }

            let session = SpeechBufferSession(continuation: continuation)
            continuation.onTermination = { _ in
                session.cancel()
            }
            session.start(text: trimmed, voiceID: voiceID, language: language)
        }
    }
}

/// Bridges AVSpeechSynthesizer's callback API to an AsyncThrowingStream.
/// Invariant: `synthesizer` and `finished` are guarded by `lock` so cancel/callback never race.
private final class SpeechBufferSession: @unchecked Sendable {
    private let lock = NSLock()
    private var synthesizer: AVSpeechSynthesizer?
    private var finished = false
    private let continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation

    init(continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation) {
        self.continuation = continuation
    }

    func start(text: String, voiceID: String?, language: String?) {
        let utterance = AVSpeechUtterance(string: text)
        if let voiceID, let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
            utterance.voice = voice
        } else if let language, let voice = AVSpeechSynthesisVoice(language: language) {
            utterance.voice = voice
        } else {
            utterance.voice = Self.detectVoice(for: text)
        }

        let synthesizer = AVSpeechSynthesizer()
        lock.withLock {
            self.synthesizer = synthesizer
        }

        synthesizer.write(utterance) { [weak self] buffer in
            guard let self else { return }
            let isFinished = self.lock.withLock { self.finished }
            guard !isFinished else { return }

            guard let pcmBuffer = buffer as? AVAudioPCMBuffer else {
                return
            }

            if pcmBuffer.frameLength == 0 {
                self.finish()
                return
            }

            let samples = Self.extractMonoFloatSamples(from: pcmBuffer)
            if !samples.isEmpty {
                self.continuation.yield(
                    AudioChunk(samples: samples, sampleRate: pcmBuffer.format.sampleRate)
                )
            }
        }
    }

    func cancel() {
        let synthesizer = lock.withLock { () -> AVSpeechSynthesizer? in
            self.finished = true
            let synth = self.synthesizer
            self.synthesizer = nil
            return synth
        }
        synthesizer?.stopSpeaking(at: .immediate)
    }

    private func finish() {
        let shouldFinish = lock.withLock { () -> Bool in
            guard !self.finished else { return false }
            self.finished = true
            self.synthesizer = nil
            return true
        }
        if shouldFinish {
            continuation.finish()
        }
    }

    private static func detectVoice(for text: String) -> AVSpeechSynthesisVoice? {
        let hasCJK = text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
        }
        let code = hasCJK ? "zh-CN" : "en-US"
        return AVSpeechSynthesisVoice(language: code)
    }

    private static func extractMonoFloatSamples(from buffer: AVAudioPCMBuffer) -> [Float] {
        let frameCount = Int(buffer.frameLength)
        let channelCount = max(Int(buffer.format.channelCount), 1)
        guard frameCount > 0 else { return [] }

        if let floatData = buffer.floatChannelData {
            if channelCount == 1 {
                return Array(UnsafeBufferPointer(start: floatData[0], count: frameCount))
            }
            var mono = [Float](repeating: 0, count: frameCount)
            let scale = 1.0 / Float(channelCount)
            for channel in 0..<channelCount {
                let src = floatData[channel]
                for i in 0..<frameCount {
                    mono[i] += src[i] * scale
                }
            }
            return mono
        }

        if let int16Data = buffer.int16ChannelData {
            let divisor: Float = 32768.0
            if channelCount == 1 {
                let src = int16Data[0]
                return (0..<frameCount).map { Float(src[$0]) / divisor }
            }
            var mono = [Float](repeating: 0, count: frameCount)
            let scale = 1.0 / (Float(channelCount) * divisor)
            for channel in 0..<channelCount {
                let src = int16Data[channel]
                for i in 0..<frameCount {
                    mono[i] += Float(src[i]) * scale
                }
            }
            return mono
        }

        return []
    }
}
