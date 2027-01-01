import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import MagpieCore

private struct MockDownloadClient: ModelDownloadClient {
    let filesByName: [String: Data]
    let repoFiles: [ModelFileSpec]
    let forcedError: Error?
    let onDownloadRequest: (@Sendable (URL, String?) -> Void)?

    init(
        filesByName: [String: Data] = [:],
        repoFiles: [ModelFileSpec] = [],
        forcedError: Error? = nil,
        onDownloadRequest: (@Sendable (URL, String?) -> Void)? = nil
    ) {
        self.filesByName = filesByName
        self.repoFiles = repoFiles
        self.forcedError = forcedError
        self.onDownloadRequest = onDownloadRequest
    }

    func downloadFile(
        from url: URL,
        bearerToken: String?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL {
        onDownloadRequest?(url, bearerToken)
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

/// Download client whose calls can be paused/resumed to deterministically exercise cancellation races.
private final class ControlledDownloadClient: ModelDownloadClient, Sendable {
    typealias Handler = @Sendable (URL, String?, @Sendable @escaping (Double) -> Void) async throws -> URL
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func downloadFile(
        from url: URL,
        bearerToken: String?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL {
        try await handler(url, bearerToken, onProgress)
    }

    func fetchHuggingFaceFiles(repoID: String, bearerToken: String?) async throws -> [ModelFileSpec] {
        []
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

        let specs = [
            ModelFileSpec(
                relativePath: TTSRuntimeKind.neuTTSBackboneFilename,
                remoteURL: URL(string: "https://huggingface.co/community/tiny-tts/resolve/main/\(TTSRuntimeKind.neuTTSBackboneFilename)")!,
                sizeBytes: 30 * 1024 * 1024
            ),
            ModelFileSpec(
                relativePath: TTSRuntimeKind.neuTTSDecoderFilename,
                remoteURL: URL(string: "https://huggingface.co/community/tiny-tts/resolve/main/\(TTSRuntimeKind.neuTTSDecoderFilename)")!,
                sizeBytes: 12 * 1024 * 1024
            ),
        ]
        let client = MockDownloadClient(repoFiles: specs)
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

    // MARK: - H2: Cancellation, retry, and delete fencing

    @Test func cancelAndRetryDownloadIgnoresStaleCallbacksAndStaleCompletion() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h2-retry")
        defer { try? FileManager.default.removeItem(at: dir) }

        let staleBackbone = Data("stale-backbone".utf8)
        let freshBackbone = Data("fresh-backbone-v2".utf8)
        let freshDecoder = Data("fresh-decoder-v2".utf8)
        let freshManifest = """
        \(Self.sha256(freshBackbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(freshDecoder))  neutts-decoder-q8_0.gguf
        """

        final class Gate: Sendable {
            private let state = Mutex<(started: Bool, released: Bool, attemptCount: Int)>((false, false, 0))
            func markFirstStarted() { state.withLock { $0.started = true } }
            var firstStarted: Bool { state.withLock { $0.started } }
            func releaseFirst() { state.withLock { $0.released = true } }
            var firstReleased: Bool { state.withLock { $0.released } }
            func nextAttempt() -> Int {
                state.withLock {
                    $0.attemptCount += 1
                    return $0.attemptCount
                }
            }
        }
        let gate = Gate()

        let client = ControlledDownloadClient { url, _, onProgress in
            if url.lastPathComponent == "neutts-backbone-q8_0.gguf" {
                let attempt = gate.nextAttempt()
                if attempt == 1 {
                    gate.markFirstStarted()
                    // Ignore cancellation briefly so attempt 1 tries to report stale progress and return after attempt 2 starts.
                    while !gate.firstReleased {
                        try? await Task.sleep(for: .milliseconds(5))
                    }
                    onProgress(0.95)
                    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("stale-\(UUID().uuidString)")
                    try staleBackbone.write(to: temp)
                    return temp
                }
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fresh-bb-\(UUID().uuidString)")
                try freshBackbone.write(to: temp)
                onProgress(1.0)
                return temp
            } else if url.lastPathComponent == "neutts-decoder-q8_0.gguf" {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fresh-dec-\(UUID().uuidString)")
                try freshDecoder.write(to: temp)
                onProgress(1.0)
                return temp
            } else if url.lastPathComponent == "SHA256SUMS" {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fresh-sums-\(UUID().uuidString)")
                try Data(freshManifest.utf8).write(to: temp)
                onProgress(1.0)
                return temp
            }
            throw ModelDownloadError.httpError(statusCode: 404, url: url)
        }

        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: client,
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )

        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        for _ in 0..<200 where !gate.firstStarted {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(gate.firstStarted)

        // Cancel attempt 1 and immediately retry attempt 2 before attempt 1 finishes unwinding.
        store.cancelDownload(modelID: DefaultModelCatalog.neuTTSMini1ID)
        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store, modelID: DefaultModelCatalog.neuTTSMini1ID)

        // Now let attempt 1 return stale progress and stale temp file.
        gate.releaseFirst()
        try? await Task.sleep(for: .milliseconds(50))

        guard case .installed(let localDir) = store.state(for: DefaultModelCatalog.neuTTSMini1ID) else {
            Issue.record("Expected attempt 2 to remain installed, got \(store.state(for: DefaultModelCatalog.neuTTSMini1ID))")
            return
        }
        let installedBackbone = try Data(contentsOf: localDir.appendingPathComponent("neutts-backbone-q8_0.gguf"))
        #expect(installedBackbone == freshBackbone)
    }

    @Test func deleteDuringInFlightDownloadFencesAndPreventsResurrection() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h2-delete")
        defer { try? FileManager.default.removeItem(at: dir) }

        let backbone = Data("backbone-data".utf8)
        let decoder = Data("decoder-data".utf8)
        let manifest = """
        \(Self.sha256(backbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(decoder))  neutts-decoder-q8_0.gguf
        """

        final class Gate: Sendable {
            private let state = Mutex<(started: Bool, allowReturn: Bool)>((false, false))
            func markStarted() { state.withLock { $0.started = true } }
            var started: Bool { state.withLock { $0.started } }
            func release() { state.withLock { $0.allowReturn = true } }
            var canReturn: Bool { state.withLock { $0.allowReturn } }
        }
        let gate = Gate()

        let client = ControlledDownloadClient { url, _, onProgress in
            if url.lastPathComponent == "neutts-backbone-q8_0.gguf" {
                gate.markStarted()
                // Simulate a client that takes a moment to unwind even after task cancellation.
                for _ in 0..<20 where !gate.canReturn {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("del-bb-\(UUID().uuidString)")
                try backbone.write(to: temp)
                onProgress(1.0)
                return temp
            } else if url.lastPathComponent == "neutts-decoder-q8_0.gguf" {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("del-dec-\(UUID().uuidString)")
                try decoder.write(to: temp)
                return temp
            } else if url.lastPathComponent == "SHA256SUMS" {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("del-sums-\(UUID().uuidString)")
                try Data(manifest.utf8).write(to: temp)
                return temp
            }
            throw ModelDownloadError.httpError(statusCode: 404, url: url)
        }

        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: client,
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )

        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        for _ in 0..<200 where !gate.started {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(gate.started)

        Task {
            try? await Task.sleep(for: .milliseconds(25))
            gate.release()
        }

        try await store.delete(modelID: DefaultModelCatalog.neuTTSMini1ID)
        try? await Task.sleep(for: .milliseconds(30))

        #expect(store.state(for: DefaultModelCatalog.neuTTSMini1ID) == .notInstalled)
        let targetDir = dir.appendingPathComponent("Models/neuphonic__neutts-mini-1", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: targetDir.path))
    }

    // MARK: - H3: Mirror HTTPS enforcement and token isolation

    @Test func rejectsHTTPAndMalformedCustomMirrorURLs() throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h3-mirror")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: MockDownloadClient(),
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )

        let rejectedURLs = [
            "http://mirror.example.com/neutts/",
            "ftp://mirror.example.com/neutts/",
            "https://user:pass@mirror.example.com/neutts/",
            "https://user@mirror.example.com/neutts/",
            "https://mirror.example.com/neutts/?token=abc",
            "https://mirror.example.com/neutts/#section",
            "https:///missing-host/",
            "   ",
        ]

        for raw in rejectedURLs {
            #expect(throws: ModelDownloadError.invalidMirrorURL(raw)) {
                try store.addCustomMirrorModel(name: "Bad Mirror", baseURLString: raw)
            }
        }

        let valid = try store.addCustomMirrorModel(name: "Good Mirror", baseURLString: "https://mirror.example.com/models/neutts")
        #expect(valid.files.allSatisfy { $0.remoteURL.scheme == "https" && $0.remoteURL.host == "mirror.example.com" })
    }

    @Test func customMirrorDownloadsNeverReceiveHuggingFaceToken() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h3-token")
        defer { try? FileManager.default.removeItem(at: dir) }

        let backbone = Data("mirror-backbone".utf8)
        let decoder = Data("mirror-decoder".utf8)
        let manifest = """
        \(Self.sha256(backbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(decoder))  neutts-decoder-q8_0.gguf
        """

        let recorded = Mutex<[(URL, String?)]>([])
        let client = MockDownloadClient(
            filesByName: [
                "neutts-backbone-q8_0.gguf": backbone,
                "neutts-decoder-q8_0.gguf": decoder,
                "SHA256SUMS": Data(manifest.utf8),
            ],
            onDownloadRequest: { url, token in
                recorded.withLock { $0.append((url, token)) }
            }
        )

        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: client,
            tokenStore: InMemoryTokenStore(initialToken: "hf_super_secret"),
            enableNeuralEngineDownloads: false
        )

        let mirror = try store.addCustomMirrorModel(name: "Trusted Mirror", baseURLString: "https://mirror.example.com/neutts")
        store.download(modelID: mirror.id)
        await Self.waitUntilNotBusy(store: store, modelID: mirror.id)

        guard case .installed = store.state(for: mirror.id) else {
            Issue.record("Expected mirror download to succeed, got \(store.state(for: mirror.id))")
            return
        }

        let mirrorCalls = recorded.withLock { $0 }
        #expect(mirrorCalls.count == 3)
        #expect(mirrorCalls.allSatisfy { $0.1 == nil })

        // Verify official Hugging Face downloads still receive the token.
        recorded.withLock { $0.removeAll() }
        store.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store, modelID: DefaultModelCatalog.neuTTSMini1ID)
        let hfCalls = recorded.withLock { $0 }
        #expect(!hfCalls.isEmpty)
        #expect(hfCalls.allSatisfy { $0.1 == "hf_super_secret" })
    }

    // MARK: - H5: Mandatory SHA256 verification

    @Test func failsWhenSHA256ManifestIsMissingOrOmitsAWeightFile() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h5-missing-sha")
        defer { try? FileManager.default.removeItem(at: dir) }

        let backbone = Data("backbone-only".utf8)
        let decoder = Data("decoder-only".utf8)

        // Case 1: SHA256SUMS missing (404).
        let missingManifestClient = MockDownloadClient(filesByName: [
            "neutts-backbone-q8_0.gguf": backbone,
            "neutts-decoder-q8_0.gguf": decoder,
        ])
        let store1 = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("s1", isDirectory: true),
            downloadClient: missingManifestClient,
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )
        store1.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store1, modelID: DefaultModelCatalog.neuTTSMini1ID)
        if case .failed = store1.state(for: DefaultModelCatalog.neuTTSMini1ID) {
            // Expected failure when SHA256SUMS is missing.
        } else {
            Issue.record("Expected failure when SHA256SUMS is missing, got \(store1.state(for: DefaultModelCatalog.neuTTSMini1ID))")
        }

        // Case 2: SHA256SUMS present but omits neutts-decoder-q8_0.gguf.
        let partialManifest = "\(Self.sha256(backbone))  neutts-backbone-q8_0.gguf\n"
        let partialManifestClient = MockDownloadClient(filesByName: [
            "neutts-backbone-q8_0.gguf": backbone,
            "neutts-decoder-q8_0.gguf": decoder,
            "SHA256SUMS": Data(partialManifest.utf8),
        ])
        let store2 = ModelRegistryStore(
            storageDirectory: dir.appendingPathComponent("s2", isDirectory: true),
            downloadClient: partialManifestClient,
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )
        store2.download(modelID: DefaultModelCatalog.neuTTSMini1ID)
        await Self.waitUntilNotBusy(store: store2, modelID: DefaultModelCatalog.neuTTSMini1ID)
        if case .failed(let message) = store2.state(for: DefaultModelCatalog.neuTTSMini1ID) {
            #expect(message.contains("Missing SHA256 checksum"))
            #expect(message.contains("neutts-decoder-q8_0.gguf"))
        } else {
            Issue.record("Expected failure when manifest omits decoder hash, got \(store2.state(for: DefaultModelCatalog.neuTTSMini1ID))")
        }
    }

    // MARK: - M3: Custom HF repo contract enforcement

    @Test func rejectsCustomHuggingFaceRepoMissingRequiredNeuTTSWeights() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-m3-contract")
        defer { try? FileManager.default.removeItem(at: dir) }

        let onlyWrongFile = [
            ModelFileSpec(
                relativePath: "voice-q8_0.gguf",
                remoteURL: URL(string: "https://huggingface.co/community/wrong-tts/resolve/main/voice-q8_0.gguf")!
            ),
        ]
        let store1 = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: MockDownloadClient(repoFiles: onlyWrongFile),
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )

        await #expect(
            throws: ModelDownloadError.missingRequiredFiles(
                repoID: "community/wrong-tts",
                missingFiles: TTSRuntimeKind.neuTTS.requiredWeightFilenames
            )
        ) {
            try await store1.addCustomHuggingFaceRepo(repoID: "community/wrong-tts")
        }
        #expect(!store1.catalog.contains(where: { $0.id == "community/wrong-tts" }))

        // Only backbone present -> decoder reported missing.
        let onlyBackbone = [
            ModelFileSpec(
                relativePath: TTSRuntimeKind.neuTTSBackboneFilename,
                remoteURL: URL(string: "https://huggingface.co/community/partial-tts/resolve/main/\(TTSRuntimeKind.neuTTSBackboneFilename)")!
            ),
        ]
        let store2 = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: MockDownloadClient(repoFiles: onlyBackbone),
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )

        await #expect(
            throws: ModelDownloadError.missingRequiredFiles(
                repoID: "community/partial-tts",
                missingFiles: [TTSRuntimeKind.neuTTSDecoderFilename]
            )
        ) {
            try await store2.addCustomHuggingFaceRepo(repoID: "community/partial-tts")
        }
    }

    // MARK: - M8: Incomplete or corrupted ANE bundles are re-downloaded

    @Test func reDownloadsIncompleteOrCorruptedNeuralEngineBundles() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-m8-ane")
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelDir = dir.appendingPathComponent("Models/neuphonic__neutts-mini-1", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)

        let backbone = Data("backbone".utf8)
        let decoder = Data("decoder".utf8)
        let prefillMil = Data("prefill-mil-good".utf8)
        let prefillWeight = Data("prefill-weight-good".utf8)
        let seanetMil = Data("seanet-mil-good".utf8)
        let manifest = """
        \(Self.sha256(backbone))  neutts-backbone-q8_0.gguf
        \(Self.sha256(decoder))  neutts-decoder-q8_0.gguf
        \(Self.sha256(prefillMil))  neutts-backbone-q8_0.prefill.mlmodelc/model.mil
        \(Self.sha256(prefillWeight))  neutts-backbone-q8_0.prefill.mlmodelc/weights/weight.bin
        \(Self.sha256(seanetMil))  neutts-decoder-q8_0.seanet1.mlmodelc/model.mil
        """

        try backbone.write(to: modelDir.appendingPathComponent("neutts-backbone-q8_0.gguf"))
        try decoder.write(to: modelDir.appendingPathComponent("neutts-decoder-q8_0.gguf"))
        try Data(manifest.utf8).write(to: modelDir.appendingPathComponent("SHA256SUMS"))

        // Bundle 1 exists on disk, but is INCOMPLETE (missing weights/weight.bin).
        let prefillDir = modelDir.appendingPathComponent("neutts-backbone-q8_0.prefill.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: prefillDir, withIntermediateDirectories: true)
        try prefillMil.write(to: prefillDir.appendingPathComponent("model.mil"))

        // Bundle 2 exists on disk, but has CORRUPTED content (wrong SHA256).
        let seanetDir = modelDir.appendingPathComponent("neutts-decoder-q8_0.seanet1.mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: seanetDir, withIntermediateDirectories: true)
        try Data("corrupted-bytes".utf8).write(to: seanetDir.appendingPathComponent("model.mil"))

        let downloadedPaths = Mutex<[String]>([])
        let client = MockDownloadClient(
            filesByName: [
                "neutts-backbone-q8_0.prefill.mlmodelc/model.mil": prefillMil,
                "neutts-backbone-q8_0.prefill.mlmodelc/weights/weight.bin": prefillWeight,
                "neutts-decoder-q8_0.seanet1.mlmodelc/model.mil": seanetMil,
            ],
            onDownloadRequest: { url, _ in
                downloadedPaths.withLock { $0.append(url.path) }
            }
        )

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
        let fetched = downloadedPaths.withLock { $0 }
        #expect(fetched.contains { $0.hasSuffix("neutts-backbone-q8_0.prefill.mlmodelc/weights/weight.bin") })
        #expect(fetched.contains { $0.hasSuffix("neutts-decoder-q8_0.seanet1.mlmodelc/model.mil") })

        let repairedWeight = try Data(contentsOf: prefillDir.appendingPathComponent("weights/weight.bin"))
        let repairedSeanet = try Data(contentsOf: seanetDir.appendingPathComponent("model.mil"))
        #expect(repairedWeight == prefillWeight)
        #expect(repairedSeanet == seanetMil)
    }

    @Test func deleteDuringActiveNeuralEngineHydrationPreventsBundleResurrection() async throws {
        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-h2-ane-delete")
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

        final class Gate: Sendable {
            private let state = Mutex<(started: Bool, released: Bool)>((false, false))
            func markStarted() { state.withLock { $0.started = true } }
            var started: Bool { state.withLock { $0.started } }
            func release() { state.withLock { $0.released = true } }
            var released: Bool { state.withLock { $0.released } }
        }
        let gate = Gate()

        let client = ControlledDownloadClient { url, _, _ in
            gate.markStarted()
            for _ in 0..<20 where !gate.released {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ane-del-\(UUID().uuidString)")
            try seanetMil.write(to: temp)
            return temp
        }

        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: client,
            tokenStore: InMemoryTokenStore(initialToken: "hf_test"),
            enableNeuralEngineDownloads: true
        )

        for _ in 0..<200 where !gate.started {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(gate.started)

        Task {
            try? await Task.sleep(for: .milliseconds(20))
            gate.release()
        }

        try await store.delete(modelID: DefaultModelCatalog.neuTTSMini1ID)
        try? await Task.sleep(for: .milliseconds(30))

        #expect(store.state(for: DefaultModelCatalog.neuTTSMini1ID) == .notInstalled)
        #expect(store.neuralEngineStates[DefaultModelCatalog.neuTTSMini1ID] == .idle)
        #expect(!FileManager.default.fileExists(atPath: modelDir.path))
    }

    @Test func refreshInstallStatesAndSynthesizerShareNeuTTSRequiredWeightsContract() async throws {
        #expect(NeuTTSSynthesizer.requiredWeightFiles == TTSRuntimeKind.neuTTS.requiredWeightFilenames)

        let dir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-m3-refresh")
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelDir = dir.appendingPathComponent("Models/neuphonic__neutts-mini-1", isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        try Data("only-backbone".utf8).write(to: modelDir.appendingPathComponent(TTSRuntimeKind.neuTTSBackboneFilename))

        let store = ModelRegistryStore(
            storageDirectory: dir,
            downloadClient: MockDownloadClient(),
            tokenStore: InMemoryTokenStore(),
            enableNeuralEngineDownloads: false
        )
        #expect(store.state(for: DefaultModelCatalog.neuTTSMini1ID) == .notInstalled)

        let synth = NeuTTSSynthesizer()
        await #expect(throws: TTSSynthesizerError.missingWeightFiles([TTSRuntimeKind.neuTTSDecoderFilename])) {
            try await synth.load(modelDirectory: modelDir)
        }
    }
}
