import Foundation

#if canImport(NeuTTS)
import NeuTTS
#endif

public actor NeuTTSSynthesizer: TTSSynthesizer {
    public nonisolated let runtime: TTSRuntimeKind = .neuTTS

    private static let requiredFiles = [
        "neutts-backbone-q8_0.gguf",
        "neutts-decoder-q8_0.gguf",
    ]

    private var loadedDirectory: URL?
    #if canImport(NeuTTS)
    private var modelHandle: OpaquePointer?
    #endif

    public init() {}

    public func load(modelDirectory: URL?) async throws {
        guard let modelDirectory else {
            throw TTSSynthesizerError.missingModelDirectory
        }

        let fm = FileManager.default
        let missing = Self.requiredFiles.filter {
            !fm.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }
        guard missing.isEmpty else {
            throw TTSSynthesizerError.missingWeightFiles(missing)
        }

        #if canImport(NeuTTS)
        await unload()
        let backbonePath = modelDirectory.appendingPathComponent("neutts-backbone-q8_0.gguf").path
        let decoderPath = modelDirectory.appendingPathComponent("neutts-decoder-q8_0.gguf").path

        var options = neutts_options_default()
        let dataDir = Bundle(identifier: "com.neuphonic.NeuTTS")?.path(forResource: "neutts-data", ofType: nil)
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
            let message = neutts_last_error().map { String(cString: $0) } ?? "status \(status)"
            throw TTSSynthesizerError.modelLoadFailed(message)
        }
        modelHandle = opened
        loadedDirectory = modelDirectory
        #else
        loadedDirectory = modelDirectory
        throw TTSSynthesizerError.runtimeNotLinked(
            "Model weights are ready, but the NeuTTS runtime XCFramework is not linked in this build. Run scripts/setup_neutts.sh to build it, or switch to System Speech in Settings."
        )
        #endif
    }

    public func unload() async {
        #if canImport(NeuTTS)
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
            let task = Task {
                do {
                    try await self.performSynthesis(
                        text: text,
                        voiceID: voiceID,
                        language: language,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func performSynthesis(
        text: String,
        voiceID: String?,
        language: String?,
        continuation: AsyncThrowingStream<AudioChunk, Error>.Continuation
    ) throws {
        #if canImport(NeuTTS)
        guard modelHandle != nil else {
            throw TTSSynthesizerError.missingModelDirectory
        }
        // Once NeuTTS is built via scripts/setup_neutts.sh, invoke neutts_synthesize /
        // neutts_synthesize_stream using the installed neutts.h header signature.
        throw TTSSynthesizerError.runtimeNotLinked(
            "NeuTTS library is linked; wire the installed neutts.h stream callback inside NeuTTSSynthesizer.performSynthesis."
        )
        #else
        throw TTSSynthesizerError.runtimeNotLinked(
            "NeuTTS runtime XCFramework is not linked in this build. Run scripts/setup_neutts.sh, or switch to System Speech in Settings."
        )
        #endif
    }
}
