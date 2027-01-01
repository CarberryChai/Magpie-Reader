import AVFoundation
import Foundation
import Synchronization

public enum AudioOutputError: Error, LocalizedError, Equatable, Sendable {
    case engineConfigurationChanged
    case audioSessionInterrupted
    case audioRouteUnavailable
    case invalidAudioFormat

    public var errorDescription: String? {
        switch self {
        case .engineConfigurationChanged:
            String(localized: "Audio output configuration changed during playback.", bundle: .main)
        case .audioSessionInterrupted:
            String(localized: "Audio playback was interrupted.", bundle: .main)
        case .audioRouteUnavailable:
            String(localized: "Audio output device became unavailable.", bundle: .main)
        case .invalidAudioFormat:
            String(localized: "Failed to configure the audio output format.", bundle: .main)
        }
    }
}

public protocol AudioOutput: Sendable {
    func play(chunk: AudioChunk, rate: Float) async throws
    func pause() async
    func resume() async throws
    func stop() async
    func setRate(_ rate: Float) async
}

private final class CancellationFlag: Sendable {
    private let state = Mutex(false)

    var isCancelled: Bool {
        state.withLock { $0 }
    }

    func cancel() {
        state.withLock { $0 = true }
    }
}

public final class AVAudioEngineOutput: AudioOutput, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.magpie.audio-output", qos: .default)
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let notificationCenter: NotificationCenter
    private var notificationTokens: [NSObjectProtocol] = []

    private var currentSampleRate: Double?
    private var isPaused = false
    private var activePlaybackID: UUID?
    private var activeContinuation: CheckedContinuation<Void, Error>?

    internal var observedEngine: AVAudioEngine { engine }

    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        registerAudioNotifications()
    }

    deinit {
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
        activeContinuation?.resume(throwing: CancellationError())
    }

    private func registerAudioNotifications() {
        let configToken = notificationCenter.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.enqueue { [weak self] in
                self?.handleConfigurationChangeOnQueue()
            }
        }
        notificationTokens.append(configToken)

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let interruptionToken = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            guard type == .began else { return }
            self?.enqueue { [weak self] in
                self?.handleSessionInterruptionOnQueue()
            }
        }
        notificationTokens.append(interruptionToken)

        let routeToken = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard reason == .oldDeviceUnavailable else { return }
            self?.enqueue { [weak self] in
                self?.handleRouteUnavailableOnQueue()
            }
        }
        notificationTokens.append(routeToken)
        #endif
    }

    private func enqueue(_ work: @escaping @Sendable () -> Void) {
        queue.async(qos: .default, flags: [.detached, .enforceQoS], execute: work)
    }

    internal func runOnAudioQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            enqueue {
                continuation.resume(returning: work())
            }
        }
    }

    internal func runThrowingOnAudioQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            enqueue {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    internal func awaitPendingContinuationForTesting(
        onRegistered: @escaping @Sendable () -> Void = {}
    ) async throws {
        let playbackID = UUID()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueue { [weak self] in
                guard let self else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.activeContinuation?.resume(throwing: CancellationError())
                self.activePlaybackID = playbackID
                self.activeContinuation = continuation
                onRegistered()
            }
        }
    }

    public func play(chunk: AudioChunk, rate: Float) async throws {
        try Task.checkCancellation()
        guard !chunk.samples.isEmpty, chunk.sampleRate > 0 else { return }

        let playbackID = UUID()
        let cancellationFlag = CancellationFlag()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enqueue { [weak self] in
                    guard let self, !cancellationFlag.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.startBufferOnQueue(
                        playbackID: playbackID,
                        chunk: chunk,
                        rate: rate,
                        continuation: continuation
                    )
                }
            }
        } onCancel: { [weak self] in
            cancellationFlag.cancel()
            self?.enqueue { [weak self] in
                self?.cancelIfActiveOnQueue(playbackID: playbackID)
            }
        }
    }

    private var isGraphPrepared: Bool {
        currentSampleRate != nil && engine.attachedNodes.contains(playerNode)
    }

    public func pause() async {
        await runOnAudioQueue { [weak self] in
            guard let self else { return }
            self.isPaused = true
            guard self.isGraphPrepared else { return }
            self.playerNode.pause()
        }
    }

    public func resume() async throws {
        try await runThrowingOnAudioQueue { [weak self] in
            guard let self else { return }
            self.isPaused = false
            guard self.isGraphPrepared else { return }
            do {
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                try session.setActive(true)
                #endif
                if !self.engine.isRunning {
                    try self.engine.start()
                }
                if !self.playerNode.isPlaying {
                    try self.playerNode.playAudio()
                }
            } catch {
                self.isPaused = true
                self.failActiveContinuationOnQueue(with: error)
                throw error
            }
        }
    }

    public func stop() async {
        await runOnAudioQueue { [weak self] in
            self?.stopOnQueue()
        }
    }

    public func setRate(_ rate: Float) async {
        await runOnAudioQueue { [weak self] in
            self?.timePitch.rate = min(max(rate, 0.5), 2.5)
        }
    }

    private func startBufferOnQueue(
        playbackID: UUID,
        chunk: AudioChunk,
        rate: Float,
        continuation: CheckedContinuation<Void, Error>
    ) {
        do {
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
                throw AudioOutputError.invalidAudioFormat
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

            activeContinuation?.resume(throwing: CancellationError())
            activePlaybackID = playbackID
            activeContinuation = continuation

            playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.enqueue { [weak self] in
                    self?.completeScheduledBufferOnQueue(playbackID: playbackID)
                }
            }
        } catch {
            continuation.resume(throwing: error)
        }
    }

    private func stopOnQueue() {
        isPaused = false
        failActiveContinuationOnQueue(with: CancellationError())
    }

    private func failActiveContinuationOnQueue(with error: Error) {
        activePlaybackID = nil
        if isGraphPrepared {
            playerNode.stop()
        }
        if let continuation = activeContinuation {
            activeContinuation = nil
            continuation.resume(throwing: error)
        }
    }

    private func handleConfigurationChangeOnQueue() {
        guard isGraphPrepared || activeContinuation != nil else { return }
        if engine.attachedNodes.contains(playerNode) {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
        currentSampleRate = nil
        isPaused = false
        failActiveContinuationOnQueue(with: AudioOutputError.engineConfigurationChanged)
    }

    #if os(iOS)
    private func handleSessionInterruptionOnQueue() {
        isPaused = true
        failActiveContinuationOnQueue(with: AudioOutputError.audioSessionInterrupted)
    }

    private func handleRouteUnavailableOnQueue() {
        isPaused = true
        failActiveContinuationOnQueue(with: AudioOutputError.audioRouteUnavailable)
    }
    #endif

    private func cancelIfActiveOnQueue(playbackID: UUID) {
        guard activePlaybackID == playbackID else { return }
        stopOnQueue()
    }

    private func completeScheduledBufferOnQueue(playbackID: UUID) {
        guard activePlaybackID == playbackID else { return }
        activePlaybackID = nil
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
            throw AudioOutputError.invalidAudioFormat
        }

        try engine.connectNode(playerNode, to: timePitch, format: format)
        try engine.connectNode(timePitch, to: engine.mainMixerNode, format: format)
        engine.prepare()
        currentSampleRate = sampleRate
    }
}
