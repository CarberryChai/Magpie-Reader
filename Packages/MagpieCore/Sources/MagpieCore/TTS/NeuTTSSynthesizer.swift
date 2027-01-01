import Foundation

#if canImport(NeuTTS)
import NeuTTS
#endif

public struct NeuTTSVoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let language: String
    public let transcript: String
    public let fileURL: URL

    public init(id: String, language: String, transcript: String, fileURL: URL) {
        self.id = id
        self.language = language
        self.transcript = transcript
        self.fileURL = fileURL
    }
}

public struct NeuTTSVoiceCatalog: Sendable {
    public static let shared = NeuTTSVoiceCatalog()

    public static let defaultVoiceByLanguage: [String: String] = [
        "zh": "lin",
        "en": "nora",
        "ja": "haruka",
        "ko": "junho",
        "fr": "elise",
        "de": "jonas",
        "es": "valeria",
        "it": "luca",
        "pt": "sofia",
    ]

    public let voices: [String: NeuTTSVoice]

    public init(bundle: Bundle? = nil) {
        let resolvedBundle = bundle ?? .module
        guard let directory = resolvedBundle.url(forResource: "NeuTTSVoices", withExtension: nil),
              let data = try? Data(contentsOf: directory.appendingPathComponent("voices.json")) else {
            self.voices = [:]
            return
        }

        struct RawEntry: Decodable {
            let language: String
            let transcript: String
        }

        guard let decoded = try? JSONDecoder().decode([String: RawEntry].self, from: data) else {
            self.voices = [:]
            return
        }

        var loaded: [String: NeuTTSVoice] = [:]
        for (id, entry) in decoded {
            let fileURL = directory.appendingPathComponent("\(id).mtv")
            if FileManager.default.fileExists(atPath: fileURL.path) {
                loaded[id] = NeuTTSVoice(
                    id: id,
                    language: entry.language,
                    transcript: entry.transcript,
                    fileURL: fileURL
                )
            }
        }
        self.voices = loaded
    }

    public func voice(id: String?, forLanguage language: String) -> NeuTTSVoice? {
        if let id, let explicit = voices[id] {
            return explicit
        }
        let base = language.split(separator: "-").first.map(String.init) ?? language
        if let preferredID = Self.defaultVoiceByLanguage[base], let preferred = voices[preferredID] {
            return preferred
        }
        if let matching = voices.values.sorted(by: { $0.id < $1.id }).first(where: { $0.language == base }) {
            return matching
        }
        return voices["nora"] ?? voices.values.sorted(by: { $0.id < $1.id }).first
    }

    public func allVoiceOptions() -> [TTSVoiceOption] {
        voiceOptions(forLanguage: nil)
    }

    public func voiceOptions(forLanguage language: String?) -> [TTSVoiceOption] {
        let languageLabels: [String: String] = [
            "zh": "中文",
            "en": "English",
            "ja": "日本語",
            "ko": "한국어",
            "fr": "Français",
            "de": "Deutsch",
            "es": "Español",
            "it": "Italiano",
            "pt": "Português",
        ]

        if let language {
            let base = TTSLanguageDetector.baseLanguage(language)
            let filtered = voices.values
                .filter { $0.language == base }
                .sorted { $0.id < $1.id }
            if !filtered.isEmpty {
                return filtered.map { voice in
                    let title = voice.id.prefix(1).uppercased() + voice.id.dropFirst()
                    return TTSVoiceOption(id: voice.id, name: title, language: voice.language)
                }
            }
        }

        let priority: [String: Int] = ["zh": 0, "en": 1, "ja": 2, "ko": 3]
        return voices.values
            .sorted { lhs, rhs in
                let lp = priority[lhs.language] ?? 10
                let rp = priority[rhs.language] ?? 10
                if lp != rp { return lp < rp }
                if lhs.language != rhs.language { return lhs.language < rhs.language }
                return lhs.id < rhs.id
            }
            .map { voice in
                let langLabel = languageLabels[voice.language] ?? voice.language.uppercased()
                let title = voice.id.prefix(1).uppercased() + voice.id.dropFirst()
                return TTSVoiceOption(id: voice.id, name: "\(title) (\(langLabel))", language: voice.language)
            }
    }
}

public actor NeuTTSSynthesizer: TTSSynthesizer {
    public nonisolated let runtime: TTSRuntimeKind = .neuTTS

    public static var isRuntimeLinked: Bool {
        #if canImport(NeuTTS)
        true
        #else
        false
        #endif
    }

    public static var runtimeVersion: String? {
        #if canImport(NeuTTS)
        neutts_version().map { String(cString: $0) }
        #else
        nil
        #endif
    }

    public static var requiredWeightFiles: [String] {
        TTSRuntimeKind.neuTTS.requiredWeightFilenames
    }

    private let voiceCatalog: NeuTTSVoiceCatalog
    private var loadedDirectory: URL?
    #if canImport(NeuTTS)
    private var modelHandle: OpaquePointer?
    private var voiceHandles: [String: OpaquePointer] = [:]
    #endif

    public init(voiceCatalog: NeuTTSVoiceCatalog = .shared) {
        self.voiceCatalog = voiceCatalog
    }

    isolated deinit {
        #if canImport(NeuTTS)
        for (_, voice) in voiceHandles {
            neutts_voice_close(voice)
        }
        if let model = modelHandle {
            neutts_model_close(model)
        }
        #endif
    }

    public func load(modelDirectory: URL?) async throws {
        guard let modelDirectory else {
            throw TTSSynthesizerError.missingModelDirectory
        }

        let fm = FileManager.default
        let missing = Self.requiredWeightFiles.filter {
            !fm.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }
        guard missing.isEmpty else {
            throw TTSSynthesizerError.missingWeightFiles(missing)
        }

        #if canImport(NeuTTS)
        await unload()
        let backbonePath = modelDirectory.appendingPathComponent(TTSRuntimeKind.neuTTSBackboneFilename).path
        let decoderPath = modelDirectory.appendingPathComponent(TTSRuntimeKind.neuTTSDecoderFilename).path

        let bundleDataDir = Bundle(identifier: "com.neuphonic.NeuTTS")?.path(forResource: "neutts-data", ofType: nil)
        let localDataDir = modelDirectory.appendingPathComponent("neutts-data")
        let dataDir = bundleDataDir ?? (fm.fileExists(atPath: localDataDir.path) ? localDataDir.path : nil)

        var options = neutts_options_default()
        var handle: OpaquePointer?

        let status: neutts_status = if let dataDir {
            dataDir.withCString { dataPath in
                options.data_dir = dataPath
                return neutts_model_open(backbonePath, decoderPath, &options, &handle)
            }
        } else {
            neutts_model_open(backbonePath, decoderPath, &options, &handle)
        }

        guard status == NEUTTS_OK, let opened = handle else {
            let message = neutts_last_error().map { String(cString: $0) } ?? "status \(status.rawValue)"
            loadedDirectory = nil
            throw TTSSynthesizerError.modelLoadFailed(message)
        }

        let prepareStatus = neutts_model_prepare(opened)
        guard prepareStatus == NEUTTS_OK else {
            let message = neutts_last_error().map { String(cString: $0) } ?? "status \(prepareStatus.rawValue)"
            neutts_model_close(opened)
            modelHandle = nil
            loadedDirectory = nil
            throw TTSSynthesizerError.modelLoadFailed("Failed to prepare model: \(message)")
        }

        modelHandle = opened
        loadedDirectory = modelDirectory
        #else
        loadedDirectory = nil
        throw TTSSynthesizerError.runtimeNotLinked(
            "Model weights are ready, but the NeuTTS runtime XCFramework is not linked in this build. Run scripts/setup_neutts.sh to build it, or switch to System Speech in Settings."
        )
        #endif
    }

    public func currentComputeBackend() async -> TTSComputeBackend? {
        #if canImport(NeuTTS)
        guard let model = modelHandle else { return nil }
        switch neutts_model_compute(model) {
        case NEUTTS_COMPUTE_NEURAL_ENGINE:
            return .neuralEngine
        case NEUTTS_COMPUTE_CPU_LOADING:
            return .loadingNeuralEngine
        default:
            return .cpu
        }
        #else
        return nil
        #endif
    }

    public func unload() async {
        #if canImport(NeuTTS)
        for (_, voice) in voiceHandles {
            neutts_voice_close(voice)
        }
        voiceHandles.removeAll()
        if let handle = modelHandle {
            neutts_model_close(handle)
            modelHandle = nil
        }
        #endif
        loadedDirectory = nil
    }

    public nonisolated func synthesizeStream(
        text: String,
        voiceID: String?,
        language: String?
    ) -> AsyncThrowingStream<AudioChunk, Error> {
        AsyncThrowingStream { continuation in
            let context = StreamContext(continuation: continuation)
            let task = Task {
                do {
                    try await self.performSynthesis(
                        text: text,
                        voiceID: voiceID,
                        language: language,
                        context: context
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                context.cancel()
                task.cancel()
            }
        }
    }

    private func performSynthesis(
        text: String,
        voiceID: String?,
        language: String?,
        context: StreamContext
    ) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        #if canImport(NeuTTS)
        guard let model = modelHandle else {
            throw TTSSynthesizerError.missingModelDirectory
        }

        var resolvedLanguage = Self.resolveLanguage(text: trimmed, hint: language)
        if neutts_supports_language(model, resolvedLanguage) == 0 {
            let base = resolvedLanguage.split(separator: "-").first.map(String.init) ?? "en"
            resolvedLanguage = neutts_supports_language(model, base) != 0 ? base : "en"
        }

        guard let voiceDescriptor = voiceCatalog.voice(id: voiceID, forLanguage: resolvedLanguage) else {
            throw TTSSynthesizerError.synthesisFailed("No bundled NeuTTS preset voice found for language '\(resolvedLanguage)'.")
        }

        let voice = try openVoiceIfNeeded(descriptor: voiceDescriptor, model: model)
        let userPointer = Unmanaged.passUnretained(context).toOpaque()

        let status = neutts_synthesize_stream(
            model,
            voice,
            trimmed,
            resolvedLanguage,
            0,
            neuTTSAudioCallback,
            userPointer,
            nil
        )

        if status != NEUTTS_OK && !context.isCancelled {
            let message = neutts_last_error().map { String(cString: $0) } ?? "status \(status.rawValue)"
            throw TTSSynthesizerError.synthesisFailed(message)
        }
        #else
        throw TTSSynthesizerError.runtimeNotLinked(
            "NeuTTS runtime XCFramework is not linked in this build. Run scripts/setup_neutts.sh, or switch to System Speech in Settings."
        )
        #endif
    }

    #if canImport(NeuTTS)
    private func openVoiceIfNeeded(descriptor: NeuTTSVoice, model: OpaquePointer) throws -> OpaquePointer {
        if let cached = voiceHandles[descriptor.id] {
            return cached
        }
        var handle: OpaquePointer?
        let status = neutts_voice_open(
            model,
            descriptor.fileURL.path,
            descriptor.transcript,
            descriptor.language,
            &handle
        )
        guard status == NEUTTS_OK, let opened = handle else {
            let message = neutts_last_error().map { String(cString: $0) } ?? "status \(status.rawValue)"
            throw TTSSynthesizerError.synthesisFailed("Failed to open voice '\(descriptor.id)': \(message)")
        }
        voiceHandles[descriptor.id] = opened
        return opened
    }
    #endif

    static func resolveLanguage(text: String, hint: String?) -> String {
        TTSLanguageDetector.detect(text: text, hint: hint)
    }
}

/// Carries cancellation flag and stream continuation across the C audio callback boundary.
/// Invariant: `cancelled` is guarded by `lock`; `AsyncThrowingStream.Continuation` is thread-safe.
private final class StreamContext: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    let continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation

    init(continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation) {
        self.continuation = continuation
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}

#if canImport(NeuTTS)
private func neuTTSAudioCallback(
    samples: UnsafePointer<Float>?,
    count: Int,
    user: UnsafeMutableRawPointer?
) -> Int32 {
    guard let user else { return 0 }
    let context = Unmanaged<StreamContext>.fromOpaque(user).takeUnretainedValue()
    guard !context.isCancelled else { return 0 }
    guard let samples, count > 0 else { return 1 }

    let buffer = Array(UnsafeBufferPointer(start: samples, count: count))
    context.continuation.yield(
        AudioChunk(samples: buffer, sampleRate: Double(NEUTTS_SAMPLE_RATE))
    )
    return 1
}
#endif
