import CryptoKit
import Foundation
import Testing
@testable import MagpieCore

private struct MockDownloadClient: ModelDownloadClient {
    let filesByName: [String: Data]
    let repoFiles: [ModelFileSpec]
    let forcedError: Error?

    init(
        filesByName: [String: Data] = [:],
        repoFiles: [ModelFileSpec] = [],
        forcedError: Error? = nil
    ) {
        self.filesByName = filesByName
        self.repoFiles = repoFiles
        self.forcedError = forcedError
    }

    func downloadFile(
        from url: URL,
        bearerToken: String?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL {
        if let forcedError { throw forcedError }
        let pathSuffix = filesByName.keys
            .sorted { $0.count > $1.count }
            .first { url.path.hasSuffix($0) }
        guard let key = pathSuffix, let data = filesByName[key] else {
            throw ModelDownloadError.httpError(statusCode: 404, url: url)
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString)")
        try data.write(to: temp)
        onProgress(1.0)
        return temp
    }

    func fetchHuggingFaceFiles(repoID: String, bearerToken: String?) async throws -> [ModelFileSpec] {
        if let forcedError { throw forcedError }
        return repoFiles
    }
}

@Suite("ModelRegistryStore")
@MainActor
struct ModelRegistryStoreTests {
    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func waitUntilNotBusy(store: ModelRegistryStore, modelID: String) async {
        for _ in 0..<200 {
            if !store.state(for: modelID).isBusy { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func downloadsVerifiesActivatesAndDeletesActiveModel() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-models")
        defer { try? FileManager.default.removeItem(at: dir) }

        let backbone = Data("fake-backbone-weights".utf8)
        let decoder = Data("fake-decoder-weights".utf8)
        let manifest = """
        \(Self.sha256(backbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(decoder)) *neutts-decoder-q8_0.gguf
        """

        let client = MockDownloadClient(filesByName: [
            "neutts-backbone-q8_0.gguf": backbone,
            "neutts-decoder-q8_0.gguf": decoder,
            "SHA256SUMS": Data(manifest.utf8),
        ])
        let tokenStore = InMemoryTokenStore()
        let store = ModelRegistryStore(storageDirectory: dir, downloadClient: client, tokenStore: tokenStore)

        #expect(store.catalog.contains(where: { $0.id == DefaultModelCatalog.neuTTSMini1ID }))
        #expect(store.activeModelID == DefaultModelCatalog.systemSpeechID)

        try store.saveHuggingFaceToken("hf_test_token")
        #expect(store.hasHuggingFaceToken == true)

        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store, modelID: DefaultModelCatalog.neuTTSMini1ID)

        guard case .installed(let localDir) = store.state(for: DefaultModelCatalog.neuTTSMini1ID) else {
            Issue.record("Expected installed state, got \(store.state(for: DefaultModelCatalog.neuTTSMini1ID))")
            return
        }
        #expect(FileManager.default.fileExists(atPath: localDir.appendingPathComponent("neutts-backbone-q8_0.gguf").path))

        var invalidated: [String] = []
        store.onWillInvalidateActiveModel = { modelID in
            invalidated.append(modelID)
        }

        await store.activate(modelID: DefaultModelCatalog.neuTTSMini1ID)
        #expect(store.activeModelID == DefaultModelCatalog.neuTTSMini1ID)
        #expect(invalidated == [DefaultModelCatalog.systemSpeechID])

        // Reloading from disk preserves installed & active model.
        let reloaded = ModelRegistryStore(storageDirectory: dir, downloadClient: client, tokenStore: tokenStore)
        #expect(reloaded.activeModelID == DefaultModelCatalog.neuTTSMini1ID)
        #expect(reloaded.state(for: DefaultModelCatalog.neuTTSMini1ID).isInstalledOrBuiltIn)

        // Deleting active model calls hook and falls back to System Speech.
        try await store.delete(modelID: DefaultModelCatalog.neuTTSMini1ID)
        #expect(invalidated == [DefaultModelCatalog.systemSpeechID, DefaultModelCatalog.neuTTSMini1ID])
        #expect(store.activeModelID == DefaultModelCatalog.systemSpeechID)
        #expect(store.state(for: DefaultModelCatalog.neuTTSMini1ID) == .notInstalled)
    }

    @Test func failsWhenSHA256ManifestDoesNotMatch() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-models-bad-sha")
        defer { try? FileManager.default.removeItem(at: dir) }

        let badManifest = String(repeating: "0", count: 64) + "  neutts-backbone-q8_0.gguf\n"
        let client = MockDownloadClient(filesByName: [
            "neutts-backbone-q8_0.gguf": Data("corrupted".utf8),
            "neutts-decoder-q8_0.gguf": Data("decoder".utf8),
            "SHA256SUMS": Data(badManifest.utf8),
        ])
        let store = ModelRegistryStore(storageDirectory: dir, downloadClient: client, tokenStore: InMemoryTokenStore())

        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store, modelID: DefaultModelCatalog.neuTTSMini1ID)

        if case .failed(let message) = store.state(for: DefaultModelCatalog.neuTTSMini1ID) {
            #expect(message.contains("SHA256 mismatch"))
        } else {
            Issue.record("Expected failed state on checksum mismatch")
        }
    }

    @Test func surfacesGatedRepoAuthenticationGuidance() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-models-auth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let repoURL = URL(string: "https://huggingface.co/neuphonic/neutts-mini-1")
        let client = MockDownloadClient(forcedError: ModelDownloadError.authenticationRequired(repoURL: repoURL))
        let store = ModelRegistryStore(storageDirectory: dir, downloadClient: client, tokenStore: InMemoryTokenStore())

        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store, modelID: DefaultModelCatalog.neuTTSMini1ID)

        if case .failed(let message) = store.state(for: DefaultModelCatalog.neuTTSMini1ID) {
            #expect(message.contains("401/403"))
            #expect(message.contains("Hugging Face"))
        } else {
            Issue.record("Expected failed state for 401/403 error")
        }
    }

    @Test func addsCustomHuggingFaceRepository() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-models-custom")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spec = ModelFileSpec(
            relativePath: "voice-q8_0.gguf",
            remoteURL: URL(string: "https://huggingface.co/community/tiny-tts/resolve/main/voice-q8_0.gguf")!,
            sizeBytes: 42 * 1024 * 1024
        )
        let client = MockDownloadClient(repoFiles: [spec])
        let store = ModelRegistryStore(storageDirectory: dir, downloadClient: client, tokenStore: InMemoryTokenStore())

        let added = try await store.addCustomHuggingFaceRepo(repoID: "community/tiny-tts", displayName: "Tiny TTS")
        #expect(added.id == "community/tiny-tts")
        #expect(added.estimatedSizeMB == 42)
        #expect(store.catalog.contains(where: { $0.id == "community/tiny-tts" }))
    }

    @Test func automaticallyDownloadsAndVerifiesNeuralEngineBundles() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-ane-fresh")
        defer { try? FileManager.default.removeItem(at: dir) }

        let backbone = Data("backbone".utf8)
        let decoder = Data("decoder".utf8)
        let prefillMil = Data("prefill-mil".utf8)
        let prefillWeight = Data("prefill-weight".utf8)
        let seanetMil = Data("seanet-mil".utf8)
        let manifest = """
        \(Self.sha256(backbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(decoder))  neutts-decoder-q8_0.gguf
        \(Self.sha256(prefillMil))  neutts-backbone-q8_0.prefill.mlmodelc/model.mil
        \(Self.sha256(prefillWeight))  neutts-backbone-q8_0.prefill.mlmodelc/weights/weight.bin
        \(Self.sha256(seanetMil))  neutts-decoder-q8_0.seanet1.mlmodelc/model.mil
        """

        let client = MockDownloadClient(filesByName: [
            "neutts-backbone-q8_0.gguf": backbone,
            "neutts-decoder-q8_0.gguf": decoder,
            "SHA256SUMS": Data(manifest.utf8),
            "neutts-backbone-q8_0.prefill.mlmodelc/model.mil": prefillMil,
            "neutts-backbone-q8_0.prefill.mlmodelc/weights/weight.bin": prefillWeight,
            "neutts-decoder-q8_0.seanet1.mlmodelc/model.mil": seanetMil,
        ])
        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: client,
            tokenStore: InMemoryTokenStore(initialToken: "hf_test"),
            enableNeuralEngineDownloads: true
        )

        var readyIDs: [String] = []
        store.onNeuralEngineBecameReady = { readyIDs.append($0) }

        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store, modelID: DefaultModelCatalog.neuTTSMini1ID)
        for _ in 0..<200 {
            if store.neuralEngineStates[DefaultModelCatalog.neuTTSMini1ID] == .ready { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(store.neuralEngineStates[DefaultModelCatalog.neuTTSMini1ID] == .ready)
        #expect(readyIDs == [DefaultModelCatalog.neuTTSMini1ID])

        guard case .installed(let localDir) = store.state(for: DefaultModelCatalog.neuTTSMini1ID) else {
            Issue.record("Expected installed model directory")
            return
        }
        #expect(FileManager.default.fileExists(atPath: localDir.appendingPathComponent("neutts-backbone-q8_0.prefill.mlmodelc/weights/weight.bin").path))
        #expect(FileManager.default.fileExists(atPath: localDir.appendingPathComponent("neutts-decoder-q8_0.seanet1.mlmodelc/model.mil").path))
    }

    @Test func autoHydratesNeuralEngineForAlreadyInstalledModelOnStartup() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-ane-hydrate")
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelDir = dir.appendingPathComponent("Models/neuphonic__neutts-mini-1", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)

        let backbone = Data("backbone".utf8)
        let decoder = Data("decoder".utf8)
        let seanetMil = Data("seanet-mil".utf8)
        let manifest = """
        \(Self.sha256(backbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(decoder))  neutts-decoder-q8_0.gguf
        \(Self.sha256(seanetMil))  neutts-decoder-q8_0.seanet1.mlmodelc/model.mil
        """
        try backbone.write(to: modelDir.appendingPathComponent("neutts-backbone-q8_0.gguf"))
        try decoder.write(to: modelDir.appendingPathComponent("neutts-decoder-q8_0.gguf"))
        try Data(manifest.utf8).write(to: modelDir.appendingPathComponent("SHA256SUMS"))

        let client = MockDownloadClient(filesByName: [
            "neutts-decoder-q8_0.seanet1.mlmodelc/model.mil": seanetMil,
        ])
        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: client,
            tokenStore: InMemoryTokenStore(initialToken: "hf_test"),
            enableNeuralEngineDownloads: true
        )

        for _ in 0..<200 {
            if store.neuralEngineStates[DefaultModelCatalog.neuTTSMini1ID] == .ready { break }
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(store.neuralEngineStates[DefaultModelCatalog.neuTTSMini1ID] == .ready)
        #expect(FileManager.default.fileExists(atPath: modelDir.appendingPathComponent("neutts-decoder-q8_0.seanet1.mlmodelc/model.mil").path))
    }
}
