import Foundation

public struct TTSVoiceOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let language: String

    public init(id: String, name: String, language: String) {
        self.id = id
        self.name = name
        self.language = language
    }
}

public struct WordTiming: Equatable, Sendable {
    public let range: Range<Int>
    public let startTime: TimeInterval
    public let endTime: TimeInterval

    public init(range: Range<Int>, startTime: TimeInterval, endTime: TimeInterval) {
        self.range = range
        self.startTime = startTime
        self.endTime = endTime
    }
}

public struct AudioChunk: Equatable, Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public let wordTimings: [WordTiming]

    public init(samples: [Float], sampleRate: Double, wordTimings: [WordTiming] = []) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.wordTimings = wordTimings
    }
}

public enum TTSSynthesizerError: Error, LocalizedError, Equatable, Sendable {
    case missingModelDirectory
    case missingWeightFiles([String])
    case runtimeNotLinked(String)
    case modelLoadFailed(String)
    case synthesisFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingModelDirectory:
            "No local model directory is installed for the selected TTS model."
        case .missingWeightFiles(let files):
            "Missing required model files: \(files.joined(separator: ", "))."
        case .runtimeNotLinked(let message):
            message
        case .modelLoadFailed(let reason):
            "Failed to load TTS model: \(reason)"
        case .synthesisFailed(let reason):
            "Speech synthesis failed: \(reason)"
        }
    }
}

public protocol TTSSynthesizer: Sendable {
    var runtime: TTSRuntimeKind { get }
    func load(modelDirectory: URL?) async throws
    func unload() async
    func synthesizeStream(
        text: String,
        voiceID: String?,
        language: String?
    ) -> AsyncThrowingStream<AudioChunk, Error>
}

public enum DefaultSynthesizerFactory {
    public static func make(runtime: TTSRuntimeKind) -> any TTSSynthesizer {
        switch runtime {
        case .system:
            SystemTTSSynthesizer()
        case .neuTTS:
            NeuTTSSynthesizer()
        }
    }
}
