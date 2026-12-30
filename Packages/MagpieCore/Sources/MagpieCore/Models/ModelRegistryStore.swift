import Foundation
import Observation

@Observable
@MainActor
public final class ModelRegistryStore {
    public private(set) var catalog: [TTSModelDescriptor] = DefaultModelCatalog.all
    public private(set) var states: [String: ModelInstallState] = [:]
    public private(set) var activeModelID: String = DefaultModelCatalog.systemSpeechID
    public private(set) var selectedVoices: [String: String] = [:]
    public private(set) var hasHuggingFaceToken: Bool = false
    public private(set) var lastError: String?

    /// Hook invoked before switching away from or deleting the currently active model.
    public var onWillInvalidateActiveModel: (@MainActor (String) async -> Void)?

    public let storageDirectory: URL
    private let modelsDirectory: URL
    private let stateFileURL: URL
    private let downloadClient: any ModelDownloadClient
    private let tokenStore: any TokenStore
    private var downloadTasks: [String: Task<Void, Never>] = [:]

    private struct PersistedState: Codable {
        var activeModelID: String
        var customModels: [TTSModelDescriptor]
        var selectedVoices: [String: String]?
    }

    public init(
        storageDirectory: URL = LibraryStore.defaultStorageDirectory,
        downloadClient: any ModelDownloadClient = URLSessionModelDownloadClient(),
        tokenStore: any TokenStore = KeychainTokenStore()
    ) {
        self.storageDirectory = storageDirectory
        self.modelsDirectory = storageDirectory.appendingPathComponent("Models", isDirectory: true)
        self.stateFileURL = storageDirectory.appendingPathComponent("models_state.json")
        self.downloadClient = downloadClient
        self.tokenStore = tokenStore

        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        loadPersistedState()
        refreshTokenPresence()
        refreshInstallStates()
    }

    public var activeModel: TTSModelDescriptor {
        catalog.first { $0.id == activeModelID } ?? DefaultModelCatalog.systemSpeech
    }

    public func selectedVoiceID(for runtime: TTSRuntimeKind, language: String? = nil) -> String? {
        let key = voiceStorageKey(runtime: runtime, language: language)
        return selectedVoices[key]
    }

    public func setSelectedVoice(_ voiceID: String?, for runtime: TTSRuntimeKind, language: String? = nil) {
        let key = voiceStorageKey(runtime: runtime, language: language)
        let trimmed = voiceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = trimmed, !value.isEmpty {
            selectedVoices[key] = value
        } else {
            selectedVoices.removeValue(forKey: key)
        }
        savePersistedState()
    }

    public func availableVoices(for runtime: TTSRuntimeKind, language: String? = nil) -> [TTSVoiceOption] {
        switch runtime {
        case .neuTTS:
            NeuTTSVoiceCatalog.shared.voiceOptions(forLanguage: language)
        case .system:
            SystemTTSSynthesizer.availableVoiceOptions(forLanguage: language)
        }
    }

    private func voiceStorageKey(runtime: TTSRuntimeKind, language: String?) -> String {
        guard let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return runtime.rawValue
        }
        return "\(runtime.rawValue):\(TTSLanguageDetector.baseLanguage(language))"
    }

    public func state(for modelID: String) -> ModelInstallState {
        states[modelID] ?? .notInstalled
    }

    public func resolvedActiveModel() -> (TTSModelDescriptor, URL?) {
        let descriptor = activeModel
        if case .installed(let dir) = state(for: descriptor.id) {
            return (descriptor, dir)
        }
        if descriptor.isBuiltIn {
            return (descriptor, nil)
        }
        return (DefaultModelCatalog.systemSpeech, nil)
    }

    public func saveHuggingFaceToken(_ token: String?) throws {
        try tokenStore.saveToken(token)
        refreshTokenPresence()
        lastError = nil
    }

    public func loadHuggingFaceToken() -> String? {
        try? tokenStore.loadToken()
    }

    public func download(modelID: String) {
        guard let descriptor = catalog.first(where: { $0.id == modelID }),
              !descriptor.isBuiltIn else { return }
        guard downloadTasks[modelID] == nil else { return }

        let token = try? tokenStore.loadToken()
        let client = downloadClient
        let targetDir = modelsDirectory.appendingPathComponent(descriptor.sanitizedDirectoryName, isDirectory: true)
        let stagingDir = modelsDirectory.appendingPathComponent(".staging-\(descriptor.sanitizedDirectoryName)-\(UUID().uuidString)", isDirectory: true)

        states[modelID] = .downloading(progress: 0, currentFile: descriptor.files.first?.relativePath ?? "")

        let task = Task { [weak self] in
            defer {
                try? FileManager.default.removeItem(at: stagingDir)
            }

            guard let owner = self else { return }

            do {
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                let totalFiles = max(descriptor.files.count, 1)

                for (index, file) in descriptor.files.enumerated() {
                    try Task.checkCancellation()
                    let baseProgress = Double(index) / Double(totalFiles)
                    let fileWeight = 1.0 / Double(totalFiles)

                    owner.states[modelID] = .downloading(progress: baseProgress, currentFile: file.relativePath)

                    let tempURL: URL
                    do {
                        let relativePath = file.relativePath
                        tempURL = try await client.downloadFile(from: file.remoteURL, bearerToken: token) { [weak owner] fileProgress in
                            let overall = min(baseProgress + fileProgress * fileWeight, 1.0)
                            Task { @MainActor [weak owner] in
                                guard let owner, case .downloading = owner.states[modelID] else { return }
                                owner.states[modelID] = .downloading(progress: overall, currentFile: relativePath)
                            }
                        }
                    } catch {
                        if file.isOptional, !(error is CancellationError) {
                            continue
                        }
                        throw error
                    }

                    let destination = stagingDir.appendingPathComponent(file.relativePath)
                    try FileManager.default.createDirectory(
                        at: destination.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.moveItem(at: tempURL, to: destination)
                }

                owner.states[modelID] = .verifying

                // Hash and move staged weights off the main actor.
                try await Task.detached(priority: .utility) {
                    try Self.verifyStagedFiles(descriptor: descriptor, stagingDir: stagingDir)
                    let fm = FileManager.default
                    if fm.fileExists(atPath: targetDir.path) {
                        try fm.removeItem(at: targetDir)
                    }
                    try fm.moveItem(at: stagingDir, to: targetDir)
                }.value

                owner.states[modelID] = .installed(localDirectory: targetDir)
                owner.downloadTasks.removeValue(forKey: modelID)
            } catch is CancellationError {
                owner.states[modelID] = .notInstalled
                owner.downloadTasks.removeValue(forKey: modelID)
            } catch {
                owner.states[modelID] = .failed(error.localizedDescription)
                owner.downloadTasks.removeValue(forKey: modelID)
            }
        }

        downloadTasks[modelID] = task
    }

    public func cancelDownload(modelID: String) {
        downloadTasks[modelID]?.cancel()
        downloadTasks.removeValue(forKey: modelID)
        states[modelID] = .notInstalled
    }

    public func activate(modelID: String) async {
        guard let descriptor = catalog.first(where: { $0.id == modelID }) else { return }
        guard descriptor.isBuiltIn || state(for: modelID).isInstalledOrBuiltIn else { return }
        guard activeModelID != modelID else { return }

        if let hook = onWillInvalidateActiveModel {
            await hook(activeModelID)
        }
        activeModelID = modelID
        savePersistedState()
    }

    public func delete(modelID: String) async throws {
        guard let descriptor = catalog.first(where: { $0.id == modelID }),
              !descriptor.isBuiltIn else { return }

        cancelDownload(modelID: modelID)

        if activeModelID == modelID {
            if let hook = onWillInvalidateActiveModel {
                await hook(modelID)
            }
            activeModelID = DefaultModelCatalog.systemSpeechID
        }

        let targetDir = modelsDirectory.appendingPathComponent(descriptor.sanitizedDirectoryName, isDirectory: true)
        if FileManager.default.fileExists(atPath: targetDir.path) {
            try FileManager.default.removeItem(at: targetDir)
        }
        states[modelID] = .notInstalled
        savePersistedState()
    }

    public func removeCustomModel(modelID: String) async throws {
        guard let descriptor = catalog.first(where: { $0.id == modelID }),
              !DefaultModelCatalog.all.contains(where: { $0.id == modelID }) else { return }
        try await delete(modelID: modelID)
        catalog.removeAll { $0.id == descriptor.id }
        states.removeValue(forKey: descriptor.id)
        savePersistedState()
    }

    @discardableResult
    public func addCustomHuggingFaceRepo(repoID: String, displayName: String? = nil) async throws -> TTSModelDescriptor {
        let normalizedRepo = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = try? tokenStore.loadToken()
        let files = try await downloadClient.fetchHuggingFaceFiles(repoID: normalizedRepo, bearerToken: token)

        let totalBytes = files.compactMap(\.sizeBytes).reduce(0, +)
        let sizeMB = totalBytes > 0 ? Int(max(1, totalBytes / (1024 * 1024))) : 0
        let label = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (label?.isEmpty == false) ? label! : normalizedRepo

        let descriptor = TTSModelDescriptor(
            id: normalizedRepo,
            name: finalName,
            summary: "Custom community model from Hugging Face (\(normalizedRepo)).",
            runtime: .neuTTS,
            repoID: normalizedRepo,
            homepageURL: URL(string: "https://huggingface.co/\(normalizedRepo)"),
            isGated: false,
            estimatedSizeMB: sizeMB,
            files: files,
            licenseSummary: "See Hugging Face model card",
            isBuiltIn: false
        )

        catalog.removeAll { $0.id == descriptor.id }
        catalog.append(descriptor)
        refreshInstallStates()
        savePersistedState()
        return descriptor
    }

    @discardableResult
    public func addCustomMirrorModel(name: String, baseURLString: String) throws -> TTSModelDescriptor {
        let trimmedBase = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        let withSlash = trimmedBase.hasSuffix("/") ? trimmedBase : "\(trimmedBase)/"
        guard let baseURL = URL(string: withSlash),
              let scheme = baseURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw ModelDownloadError.invalidMirrorURL(baseURLString)
        }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? (baseURL.host ?? "Custom Mirror") : cleanName
        let id = "mirror/\(finalName.lowercased().replacingOccurrences(of: " ", with: "-"))-\(UUID().uuidString.prefix(6))"

        let descriptor = TTSModelDescriptor(
            id: id,
            name: finalName,
            summary: "NeuTTS-compatible weights hosted at \(baseURL.absoluteString).",
            runtime: .neuTTS,
            repoID: baseURL.absoluteString,
            homepageURL: baseURL,
            isGated: false,
            estimatedSizeMB: 81,
            files: [
                ModelFileSpec(
                    relativePath: "neutts-backbone-q8_0.gguf",
                    remoteURL: baseURL.appendingPathComponent("neutts-backbone-q8_0.gguf")
                ),
                ModelFileSpec(
                    relativePath: "neutts-decoder-q8_0.gguf",
                    remoteURL: baseURL.appendingPathComponent("neutts-decoder-q8_0.gguf")
                ),
                ModelFileSpec(
                    relativePath: "SHA256SUMS",
                    remoteURL: baseURL.appendingPathComponent("SHA256SUMS"),
                    isOptional: true
                ),
            ],
            licenseSummary: "See mirror source",
            isBuiltIn: false
        )

        catalog.append(descriptor)
        states[descriptor.id] = .notInstalled
        savePersistedState()
        return descriptor
    }

    // MARK: - Verification

    private nonisolated static func verifyStagedFiles(descriptor: TTSModelDescriptor, stagingDir: URL) throws {
        var manifestHashes: [String: String] = [:]
        let sumsURL = stagingDir.appendingPathComponent("SHA256SUMS")
        if FileManager.default.fileExists(atPath: sumsURL.path),
           let content = try? String(contentsOf: sumsURL, encoding: .utf8) {
            manifestHashes = SHA256Verifier.parseManifest(content)
        }

        for file in descriptor.files {
            guard file.relativePath != "SHA256SUMS" else { continue }
            let fileURL = stagingDir.appendingPathComponent(file.relativePath)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                if file.isOptional { continue }
                throw ModelDownloadError.noModelFilesFound(descriptor.id)
            }
            let expected = file.expectedSHA256?.lowercased() ?? manifestHashes[file.relativePath]
            guard let expected else { continue }
            let actual = try SHA256Verifier.sha256Hex(of: fileURL)
            if actual != expected {
                throw ModelDownloadError.checksumMismatch(
                    file: file.relativePath,
                    expected: expected,
                    actual: actual
                )
            }
        }
    }

    // MARK: - Persistence

    private func refreshTokenPresence() {
        let token = try? tokenStore.loadToken()
        hasHuggingFaceToken = (token?.isEmpty == false)
    }

    private func refreshInstallStates() {
        let fm = FileManager.default
        for descriptor in catalog {
            if descriptor.isBuiltIn {
                states[descriptor.id] = .builtIn
                continue
            }
            let targetDir = modelsDirectory.appendingPathComponent(descriptor.sanitizedDirectoryName, isDirectory: true)
            let requiredFiles = descriptor.files.filter { !$0.isOptional }
            let allPresent = !requiredFiles.isEmpty && requiredFiles.allSatisfy {
                fm.fileExists(atPath: targetDir.appendingPathComponent($0.relativePath).path)
            }
            states[descriptor.id] = allPresent ? .installed(localDirectory: targetDir) : .notInstalled
        }
        if !catalog.contains(where: { $0.id == activeModelID }) || !state(for: activeModelID).isInstalledOrBuiltIn {
            activeModelID = DefaultModelCatalog.systemSpeechID
        }
    }

    private func loadPersistedState() {
        guard FileManager.default.fileExists(atPath: stateFileURL.path),
              let data = try? Data(contentsOf: stateFileURL),
              let persisted = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            catalog = DefaultModelCatalog.all
            activeModelID = DefaultModelCatalog.systemSpeechID
            return
        }
        catalog = DefaultModelCatalog.all + persisted.customModels.filter { custom in
            !DefaultModelCatalog.all.contains(where: { $0.id == custom.id })
        }
        activeModelID = persisted.activeModelID
        selectedVoices = persisted.selectedVoices ?? [:]
    }

    private func savePersistedState() {
        let custom = catalog.filter { item in
            !DefaultModelCatalog.all.contains(where: { $0.id == item.id })
        }
        let persisted = PersistedState(
            activeModelID: activeModelID,
            customModels: custom,
            selectedVoices: selectedVoices
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(persisted)
            try data.write(to: stateFileURL, options: .atomic)
        } catch {
            lastError = "Failed to save model registry: \(error.localizedDescription)"
        }
    }
}
