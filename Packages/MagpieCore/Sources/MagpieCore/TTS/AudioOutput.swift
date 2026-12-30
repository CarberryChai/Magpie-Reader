import AVFoundation
import Foundation

public protocol AudioOutput: Sendable {
    func play(chunk: AudioChunk, rate: Float) async throws
    func pause() async
    func resume() async
    func stop() async
    func setRate(_ rate: Float) async
}

public actor AVAudioEngineOutput: AudioOutput {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()

    private var currentSampleRate: Double?
    private var isPaused = false
    private var playbackGeneration = 0
    private var activeContinuation: CheckedContinuation<Void, Error>?

    public init() {}

    public func play(chunk: AudioChunk, rate: Float) async throws {
        try Task.checkCancellation()
        guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return }

        try prepareGraphIfNeeded(sampleRate: chunk.sampleRate)
        timePitch.rate = min(max(rate, 0.5), 2.5)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: chunk.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(chunk.samples.count)
        ) else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(chunk.samples.count)
        if let channel = buffer.floatChannelData?[0] {
            chunk.samples.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    channel.update(from: base, count: source.count)
                }
            }
        }

        if !engine.isRunning {
            try engine.start()
        }
        if !playerNode.isPlaying && !isPaused {
            try playerNode.playAudio()
        }

        playbackGeneration += 1
        let generation = playbackGeneration

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                activeContinuation?.resume(throwing: CancellationError())
                activeContinuation = continuation

                playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    Task {
                        await self?.completeScheduledBuffer(generation: generation)
                    }
                }
            }
        } onCancel: {
            Task {
                await self.stop()
            }
        }
    }

    private var isGraphPrepared: Bool {
        currentSampleRate != nil && engine.attachedNodes.contains(playerNode)
    }

    public func pause() async {
        isPaused = true
        guard isGraphPrepared else { return }
        playerNode.pause()
    }

    public func resume() async {
        isPaused = false
        guard isGraphPrepared else { return }
        if !engine.isRunning {
            try? engine.start()
        }
        if !playerNode.isPlaying {
            try? playerNode.playAudio()
        }
    }

    public func stop() async {
        isPaused = false
        playbackGeneration += 1
        if isGraphPrepared {
            playerNode.stop()
        }
        if let continuation = activeContinuation {
            activeContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    public func setRate(_ rate: Float) async {
        timePitch.rate = min(max(rate, 0.5), 2.5)
    }

    private func completeScheduledBuffer(generation: Int) {
        guard generation == playbackGeneration else { return }
        if let continuation = activeContinuation {
            activeContinuation = nil
            continuation.resume()
        }
    }

    private func prepareGraphIfNeeded(sampleRate: Double) throws {
        if currentSampleRate == sampleRate, engine.attachedNodes.contains(playerNode) {
            return
        }

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        #endif

        if engine.isRunning {
            playerNode.stop()
            engine.stop()
        }
        if engine.attachedNodes.contains(playerNode) {
            engine.disconnectNodeOutput(playerNode)
        } else {
            engine.attach(playerNode)
        }
        if engine.attachedNodes.contains(timePitch) {
            engine.disconnectNodeOutput(timePitch)
        } else {
            engine.attach(timePitch)
        }

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            return
        }

        try engine.connectNode(playerNode, to: timePitch, format: format)
        try engine.connectNode(timePitch, to: engine.mainMixerNode, format: format)
        engine.prepare()
        currentSampleRate = sampleRate
    }
}
