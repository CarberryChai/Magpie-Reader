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

public enum TTSLanguageDetector {
    public static func baseLanguage(_ language: String) -> String {
        let lower = language.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let base = lower.split(separator: "-").first.map(String.init) ?? lower
        return base.isEmpty ? "en" : base
    }

    public static func detect(text: String?, hint: String?) -> String {
        if let text, !text.isEmpty {
            var hasKana = false
            var hasHangul = false
            var hasHan = false
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x30FF).contains(v) {
                    hasKana = true
                } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) {
                    hasHangul = true
                } else if (0x4E00...0x9FFF).contains(v) {
                    hasHan = true
                }
            }
            if hasKana { return "ja" }
            if hasHangul { return "ko" }
            if hasHan { return "zh" }
        }

        guard let hint = hint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty else {
            return "en"
        }
        let lower = hint.lowercased().replacingOccurrences(of: "_", with: "-")
        if lower == "en-gb" { return "en-GB" }
        return baseLanguage(lower)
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
            String(localized: "No local model directory is installed for the selected TTS model.", bundle: .main)
        case .missingWeightFiles(let files):
            String(localized: "Missing required model files: \(files.joined(separator: ", ")).", bundle: .main)
        case .runtimeNotLinked(let message):
            message
        case .modelLoadFailed(let reason):
            String(localized: "Failed to load TTS model: \(reason)", bundle: .main)
        case .synthesisFailed(let reason):
            String(localized: "Speech synthesis failed: \(reason)", bundle: .main)
        }
    }
}

public enum TTSComputeBackend: String, Equatable, Sendable {
    case cpu
    case loadingNeuralEngine
    case neuralEngine

    public var shortLabel: String {
        switch self {
        case .cpu: "CPU"
        case .loadingNeuralEngine: "Loading ANE"
        case .neuralEngine: "ANE"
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
    func currentComputeBackend() async -> TTSComputeBackend?
}

public extension TTSSynthesizer {
    func currentComputeBackend() async -> TTSComputeBackend? {
        nil
    }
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
