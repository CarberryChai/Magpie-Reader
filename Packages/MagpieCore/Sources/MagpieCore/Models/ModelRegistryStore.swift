import Foundation
import Observation

@Observable
@MainActor
public final class ModelRegistryStore {
    public private(set) var catalog: [TTSModelDescriptor] = DefaultModelCatalog.all
    public private(set) var states: [String: ModelInstallState] = [:]
    public private(set) var neuralEngineStates: [String: NeuralEngineInstallState] = [:]
    public private(set) var activeModelID: String = DefaultModelCatalog.systemSpeechID
    public private(set) var selectedVoices: [String: String] = [:]
    public private(set) var hasHuggingFaceToken: Bool = false
    public private(set) var lastError: String?

    /// Hook invoked before switching away from or deleting the currently active model.
    public var onWillInvalidateActiveModel: (@MainActor (String) async -> Void)?
    /// Hook invoked when Neural Engine `.mlmodelc` bundles finish installing for a model.
    public var onNeuralEngineBecameReady: (@MainActor (String) async -> Void)?

    public let storageDirectory: URL
    public let enableNeuralEngineDownloads: Bool
    private let modelsDirectory: URL
    private let stateFileURL: URL
    private let downloadClient: any ModelDownloadClient
    private let tokenStore: any TokenStore
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var neuralEngineTasks: [String: Task<Void, Never>] = [:]
    private var downloadTokens: [String: UInt64] = [:]
    private var neuralEngineTokens: [String: UInt64] = [:]
    private var cancellingTasks: [String: [UUID: Task<Void, Never>]] = [:]
    private var nextOperationToken: UInt64 = 0

    /// Whether this device supports NeuTTS Apple Neural Engine acceleration (FEAT_I8MM, non-simulator).
    public static var supportsNeuralEngine: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        var has: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm.FEAT_I8MM", &has, &size, nil, 0) == 0 && has != 0
        #endif
    }

    private struct PersistedState: Codable {
        var activeModelID: String
        var customModels: [TTSModelDescriptor]
        var selectedVoices: [String: String]?
    }

    public init(
        storageDirectory: URL = LibraryStore.defaultStorageDirectory,
        downloadClient: any ModelDownloadClient = URLSessionModelDownloadClient(),
        tokenStore: any TokenStore = KeychainTokenStore(),
        enableNeuralEngineDownloads: Bool = ModelRegistryStore.supportsNeuralEngine
    ) {
        self.storageDirectory = storageDirectory
        self.modelsDirectory = storageDirectory.appendingPathComponent("Models", isDirectory: true)
        self.stateFileURL = storageDirectory.appendingPathComponent("models_state.json")
        self.downloadClient = downloadClient
        self.tokenStore = tokenStore
        self.enableNeuralEngineDownloads = enableNeuralEngineDownloads

        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        loadPersistedState()
        refreshTokenPresence()
        refreshInstallStates()

        if enableNeuralEngineDownloads {
            for descriptor in catalog where descriptor.runtime == .neuTTS {
                if case .installed = state(for: descriptor.id) {
                    hydrateNeuralEngineIfNeeded(for: descriptor.id)
                }
            }
        }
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

        if hasHuggingFaceToken && enableNeuralEngineDownloads {
            for descriptor in catalog where descriptor.runtime == .neuTTS {
                if case .installed = state(for: descriptor.id) {
                    hydrateNeuralEngineIfNeeded(for: descriptor.id)
                }
            }
        }
    }

    public func loadHuggingFaceToken() -> String? {
        try? tokenStore.loadToken()
    }

    public func download(modelID: String) {
        guard let descriptor = catalog.first(where: { $0.id == modelID }),
              !descriptor.isBuiltIn else { return }
        guard downloadTasks[modelID] == nil else { return }

        let token = nextToken()
        downloadTokens[modelID] = token

        let hfToken = try? tokenStore.loadToken()
        let client = downloadClient
        let targetDir = modelsDirectory.appendingPathComponent(descriptor.sanitizedDirectoryName, isDirectory: true)
        let stagingDir = modelsDirectory.appendingPathComponent(".staging-\(descriptor.sanitizedDirectoryName)-\(UUID().uuidString)", isDirectory: true)

        states[modelID] = .downloading(progress: 0, currentFile: descriptor.files.first?.relativePath ?? "")

        let task = Task { [weak self] in
            defer {
                try? FileManager.default.removeItem(at: stagingDir)
                if let owner = self, owner.downloadTokens[modelID] == token {
                    owner.downloadTasks.removeValue(forKey: modelID)
                    owner.downloadTokens.removeValue(forKey: modelID)
                }
            }

            guard let owner = self else { return }

            do {
                guard owner.isCurrentDownload(token, for: modelID) else {
                    throw CancellationError()
                }

                for file in descriptor.files {
                    _ = try ModelPathValidator.validateRelativePath(file.relativePath)
                }

                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                let totalFiles = max(descriptor.files.count, 1)

                for (index, file) in descriptor.files.enumerated() {
                    guard owner.isCurrentDownload(token, for: modelID) else {
                        throw CancellationError()
                    }
                    let baseProgress = Double(index) / Double(totalFiles)
                    let fileWeight = 1.0 / Double(totalFiles)

                    owner.states[modelID] = .downloading(progress: baseProgress, currentFile: file.relativePath)

                    let tempURL: URL
                    do {
                        let relativePath = file.relativePath
                        let fileToken = URLSessionModelDownloadClient.shouldAttachHuggingFaceAuth(for: file.remoteURL) ? hfToken : nil
                        tempURL = try await client.downloadFile(from: file.remoteURL, bearerToken: fileToken) { [weak owner] fileProgress in
                            let overall = min(baseProgress + fileProgress * fileWeight, 1.0)
                            Task { @MainActor [weak owner] in
                                guard let owner,
                                      owner.downloadTokens[modelID] == token,
                                      case .downloading = owner.states[modelID] else {
                                    return
                                }
                                owner.states[modelID] = .downloading(progress: overall, currentFile: relativePath)
                            }
                        }
                    } catch {
                        if error is CancellationError || Task.isCancelled || !owner.isCurrentDownload(token, for: modelID) {
                            throw CancellationError()
                        }
                        if file.isOptional {
                            continue
                        }
                        throw error
                    }

                    guard owner.isCurrentDownload(token, for: modelID) else {
                        try? FileManager.default.removeItem(at: tempURL)
                        throw CancellationError()
                    }

                    let destination = try ModelPathValidator.resolveSafeURL(baseDirectory: stagingDir, relativePath: file.relativePath)
                    do {
                        try FileManager.default.createDirectory(
                            at: destination.deletingLastPathComponent(),
                            withIntermediateDirectories: true
                        )
                        if FileManager.default.fileExists(atPath: destination.path) {
                            try FileManager.default.removeItem(at: destination)
                        }
                        try FileManager.default.moveItem(at: tempURL, to: destination)
                    } catch {
                        try? FileManager.default.removeItem(at: tempURL)
                        throw error
                    }
                }

                guard owner.isCurrentDownload(token, for: modelID) else {
                    throw CancellationError()
                }
                owner.states[modelID] = .verifying

                // Verify staged weights off the main actor with cancellation forwarded.
                try await Self.runCancellableDetached(priority: .utility) {
                    try Self.verifyStagedFiles(descriptor: descriptor, stagingDir: stagingDir)
                }

                // Re-verify token synchronously on MainActor before committing staged files into targetDir.
                guard owner.isCurrentDownload(token, for: modelID) else {
                    throw CancellationError()
                }
                try Self.atomicReplaceItem(at: targetDir, with: stagingDir, trashParent: owner.modelsDirectory)

                owner.states[modelID] = .installed(localDirectory: targetDir)
                owner.downloadTasks.removeValue(forKey: modelID)
                owner.downloadTokens.removeValue(forKey: modelID)
                if owner.enableNeuralEngineDownloads && descriptor.runtime == .neuTTS {
                    owner.hydrateNeuralEngineIfNeeded(for: modelID)
                }
            } catch is CancellationError {
                if owner.downloadTokens[modelID] == token {
                    owner.states[modelID] = .notInstalled
                }
            } catch {
                if owner.downloadTokens[modelID] == token {
                    owner.states[modelID] = .failed(error.localizedDescription)
                }
            }
        }

        downloadTasks[modelID] = task
    }

    public func cancelDownload(modelID: String) {
        _ = cancelAndCollectTasks(for: modelID)
        states[modelID] = .notInstalled
        neuralEngineStates[modelID] = enableNeuralEngineDownloads ? .idle : .unavailable
    }

    public func hydrateNeuralEngineIfNeeded(for modelID: String) {
        guard enableNeuralEngineDownloads else {
            neuralEngineStates[modelID] = .unavailable
            return
        }
        guard let descriptor = catalog.first(where: { $0.id == modelID }),
              descriptor.runtime == .neuTTS,
              case .installed(let targetDir) = state(for: modelID),
              neuralEngineTasks[modelID] == nil else {
            return
        }
        guard let sumsSpec = descriptor.files.first(where: { $0.relativePath == "SHA256SUMS" }) else {
            neuralEngineStates[modelID] = .idle
            return
        }

        let token = nextToken()
        neuralEngineTokens[modelID] = token

        let hfToken = try? tokenStore.loadToken()
        let client = downloadClient
        let baseURL = sumsSpec.remoteURL.deletingLastPathComponent()
        let stagingRoot = modelsDirectory.appendingPathComponent(
            ".ane-staging-\(descriptor.sanitizedDirectoryName)-\(UUID().uuidString)",
            isDirectory: true
        )

        let task = Task { [weak self] in
            defer {
                try? FileManager.default.removeItem(at: stagingRoot)
                if let owner = self, owner.neuralEngineTokens[modelID] == token {
                    owner.neuralEngineTasks.removeValue(forKey: modelID)
                    owner.neuralEngineTokens.removeValue(forKey: modelID)
                }
            }
            guard let owner = self else { return }

            do {
                guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                    throw CancellationError()
                }

                let fm = FileManager.default
                let sumsURL = targetDir.appendingPathComponent("SHA256SUMS")
                if !fm.fileExists(atPath: sumsURL.path) {
                    let sumsToken = URLSessionModelDownloadClient.shouldAttachHuggingFaceAuth(for: sumsSpec.remoteURL) ? hfToken : nil
                    let tempSums = try await client.downloadFile(from: sumsSpec.remoteURL, bearerToken: sumsToken) { _ in }
                    guard owner.isCurrentNeuralEngine(token, for: modelID),
                          case .installed(let currentDir) = owner.state(for: modelID),
                          currentDir == targetDir,
                          fm.fileExists(atPath: targetDir.path) else {
                        try? fm.removeItem(at: tempSums)
                        throw CancellationError()
                    }
                    do {
                        if fm.fileExists(atPath: sumsURL.path) {
                            try fm.removeItem(at: sumsURL)
                        }
                        try fm.moveItem(at: tempSums, to: sumsURL)
                    } catch {
                        try? fm.removeItem(at: tempSums)
                        throw error
                    }
                }

                let manifestText = try String(contentsOf: sumsURL, encoding: .utf8)
                let manifest = SHA256Verifier.parseManifest(manifestText)

                var bundles: [String: [(path: String, hash: String)]] = [:]
                for (path, hash) in manifest {
                    guard let segments = try? ModelPathValidator.validateRelativePath(path),
                          segments.count >= 2,
                          let top = segments.first,
                          top.hasSuffix(".mlmodelc") else {
                        continue
                    }
                    bundles[top, default: []].append((path, hash))
                }

                guard !bundles.isEmpty else {
                    if owner.isCurrentNeuralEngine(token, for: modelID) {
                        owner.neuralEngineStates[modelID] = .idle
                    }
                    return
                }

                // Verify all manifest files and SHA256 hashes inside existing ANE bundles off the main actor.
                let sortedBundles = bundles.sorted { $0.key < $1.key }
                let missingBundles = try await Self.runCancellableDetached(priority: .utility) {
                    var missing: [(key: String, value: [(path: String, hash: String)])] = []
                    for bundle in sortedBundles {
                        try Task.checkCancellation()
                        if !(try Self.isNeuralEngineBundleValid(
                            bundleName: bundle.key,
                            entries: bundle.value,
                            in: targetDir
                        )) {
                            missing.append(bundle)
                        }
                    }
                    return missing
                }

                guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                    throw CancellationError()
                }

                guard !missingBundles.isEmpty else {
                    owner.neuralEngineStates[modelID] = .ready
                    return
                }

                let totalFiles = missingBundles.reduce(0) { $0 + $1.value.count }
                var completedFiles = 0
                owner.neuralEngineStates[modelID] = .downloading(progress: 0)

                for (bundleName, entries) in missingBundles {
                    guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                        throw CancellationError()
                    }
                    let bundleStagingDir = try ModelPathValidator.resolveSafeURL(baseDirectory: stagingRoot, relativePath: bundleName)
                    try fm.createDirectory(at: bundleStagingDir, withIntermediateDirectories: true)

                    for entry in entries.sorted(by: { $0.path < $1.path }) {
                        guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                            throw CancellationError()
                        }
                        let fileURL = try ModelPathValidator.appendRelativePath(entry.path, to: baseURL)
                        let fileToken = URLSessionModelDownloadClient.shouldAttachHuggingFaceAuth(for: fileURL) ? hfToken : nil
                        let baseProgress = Double(completedFiles) / Double(max(totalFiles, 1))
                        let fileWeight = 1.0 / Double(max(totalFiles, 1))

                        let tempURL = try await client.downloadFile(from: fileURL, bearerToken: fileToken) { [weak owner] fileProgress in
                            let overall = min(baseProgress + fileProgress * fileWeight, 1.0)
                            Task { @MainActor [weak owner] in
                                guard let owner,
                                      owner.neuralEngineTokens[modelID] == token,
                                      case .downloading = owner.neuralEngineStates[modelID] else {
                                    return
                                }
                                owner.neuralEngineStates[modelID] = .downloading(progress: overall)
                            }
                        }

                        guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                            try? fm.removeItem(at: tempURL)
                            throw CancellationError()
                        }

                        // Verify SHA256 off the main actor before placing in staging.
                        do {
                            try await Self.runCancellableDetached(priority: .utility) {
                                let actual = try SHA256Verifier.sha256Hex(of: tempURL)
                                guard actual == entry.hash else {
                                    throw ModelDownloadError.checksumMismatch(
                                        file: entry.path,
                                        expected: entry.hash,
                                        actual: actual
                                    )
                                }
                            }
                        } catch {
                            try? fm.removeItem(at: tempURL)
                            throw error
                        }

                        guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                            try? fm.removeItem(at: tempURL)
                            throw CancellationError()
                        }

                        let destURL = try ModelPathValidator.resolveSafeURL(baseDirectory: stagingRoot, relativePath: entry.path)
                        do {
                            try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                            if fm.fileExists(atPath: destURL.path) {
                                try fm.removeItem(at: destURL)
                            }
                            try fm.moveItem(at: tempURL, to: destURL)
                        } catch {
                            try? fm.removeItem(at: tempURL)
                            throw error
                        }
                        completedFiles += 1
                    }

                    guard owner.isCurrentNeuralEngine(token, for: modelID),
                          case .installed(let currentDir) = owner.state(for: modelID),
                          currentDir == targetDir,
                          fm.fileExists(atPath: targetDir.path) else {
                        throw CancellationError()
                    }

                    let finalBundleDir = try ModelPathValidator.resolveSafeURL(baseDirectory: targetDir, relativePath: bundleName)
                    try Self.atomicReplaceItem(at: finalBundleDir, with: bundleStagingDir, trashParent: owner.modelsDirectory)
                }

                guard owner.isCurrentNeuralEngine(token, for: modelID) else {
                    throw CancellationError()
                }

                owner.neuralEngineStates[modelID] = .ready
                owner.neuralEngineTasks.removeValue(forKey: modelID)
                owner.neuralEngineTokens.removeValue(forKey: modelID)
                if let hook = owner.onNeuralEngineBecameReady {
                    await hook(modelID)
                }
            } catch is CancellationError {
                if owner.neuralEngineTokens[modelID] == token {
                    owner.neuralEngineStates[modelID] = owner.enableNeuralEngineDownloads ? .idle : .unavailable
                }
            } catch {
                if owner.neuralEngineTokens[modelID] == token {
                    owner.neuralEngineStates[modelID] = .failed(error.localizedDescription)
                }
            }
        }

        neuralEngineTasks[modelID] = task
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

        let pendingTasks = cancelAndCollectTasks(for: modelID)
        states[modelID] = .notInstalled
        neuralEngineStates[modelID] = enableNeuralEngineDownloads ? .idle : .unavailable

        for task in pendingTasks {
            await task.value
        }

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
        if downloadTasks[modelID] == nil {
            states[modelID] = .notInstalled
            neuralEngineStates[modelID] = enableNeuralEngineDownloads ? .idle : .unavailable
        }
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
        let (owner, repo) = try ModelPathValidator.validateHuggingFaceRepoID(repoID)
        let normalizedRepo = "\(owner)/\(repo)"
        let token = try? tokenStore.loadToken()
        let files = try await downloadClient.fetchHuggingFaceFiles(repoID: normalizedRepo, bearerToken: token)

        let presentPaths = Set(files.map(\.relativePath))
        let missingRequired = TTSRuntimeKind.neuTTS.requiredWeightFilenames.filter { !presentPaths.contains($0) }
        guard missingRequired.isEmpty else {
            throw ModelDownloadError.missingRequiredFiles(repoID: normalizedRepo, missingFiles: missingRequired)
        }

        let totalBytes = files.compactMap(\.sizeBytes).reduce(0, +)
        let sizeMB = totalBytes > 0 ? Int(max(1, totalBytes / (1024 * 1024))) : 0
        let label = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = (label?.isEmpty == false) ? label! : normalizedRepo

        var homepageComponents = URLComponents()
        homepageComponents.scheme = "https"
        homepageComponents.host = "huggingface.co"
        homepageComponents.path = "/\(owner)/\(repo)"

        let descriptor = TTSModelDescriptor(
            id: normalizedRepo,
            name: finalName,
            summary: "Custom community model from Hugging Face (\(normalizedRepo)).",
            runtime: .neuTTS,
            repoID: normalizedRepo,
            homepageURL: homepageComponents.url,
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
        guard !trimmedBase.isEmpty,
              var components = URLComponents(string: trimmedBase),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw ModelDownloadError.invalidMirrorURL(baseURLString)
        }

        if !components.path.hasSuffix("/") {
            components.path += "/"
        }
        guard let baseURL = components.url, baseURL.host?.isEmpty == false else {
            throw ModelDownloadError.invalidMirrorURL(baseURLString)
        }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? host : cleanName
        let id = "mirror/\(finalName.lowercased().replacingOccurrences(of: " ", with: "-"))-\(UUID().uuidString.prefix(6))"

        let weightSpecs = try TTSRuntimeKind.neuTTS.requiredWeightFilenames.map { filename in
            ModelFileSpec(
                relativePath: filename,
                remoteURL: try ModelPathValidator.appendRelativePath(filename, to: baseURL)
            )
        }
        let sumsSpec = ModelFileSpec(
            relativePath: "SHA256SUMS",
            remoteURL: try ModelPathValidator.appendRelativePath("SHA256SUMS", to: baseURL),
            isOptional: false
        )

        let descriptor = TTSModelDescriptor(
            id: id,
            name: finalName,
            summary: "NeuTTS-compatible weights hosted at \(baseURL.absoluteString).",
            runtime: .neuTTS,
            repoID: baseURL.absoluteString,
            homepageURL: baseURL,
            isGated: false,
            estimatedSizeMB: 81,
            files: weightSpecs + [sumsSpec],
            licenseSummary: "See mirror source",
            isBuiltIn: false
        )

        catalog.append(descriptor)
        states[descriptor.id] = .notInstalled
        savePersistedState()
        return descriptor
    }

    // MARK: - Operation Fencing

    private func nextToken() -> UInt64 {
        nextOperationToken &+= 1
        return nextOperationToken
    }

    private func isCurrentDownload(_ token: UInt64, for modelID: String) -> Bool {
        downloadTokens[modelID] == token && !Task.isCancelled
    }

    private func isCurrentNeuralEngine(_ token: UInt64, for modelID: String) -> Bool {
        neuralEngineTokens[modelID] == token && !Task.isCancelled
    }

    private func cancelAndCollectTasks(for modelID: String) -> [Task<Void, Never>] {
        var tasks: [Task<Void, Never>] = []
        if let existing = cancellingTasks[modelID]?.values {
            tasks.append(contentsOf: existing)
        }

        downloadTokens.removeValue(forKey: modelID)
        if let task = downloadTasks.removeValue(forKey: modelID) {
            trackCancellingTask(task, for: modelID)
            task.cancel()
            tasks.append(task)
        }

        neuralEngineTokens.removeValue(forKey: modelID)
        if let task = neuralEngineTasks.removeValue(forKey: modelID) {
            trackCancellingTask(task, for: modelID)
            task.cancel()
            tasks.append(task)
        }

        return tasks
    }

    private func trackCancellingTask(_ task: Task<Void, Never>, for modelID: String) {
        let trackID = UUID()
        cancellingTasks[modelID, default: [:]][trackID] = task
        Task { @MainActor [weak self] in
            await task.value
            self?.cancellingTasks[modelID]?.removeValue(forKey: trackID)
            if self?.cancellingTasks[modelID]?.isEmpty == true {
                self?.cancellingTasks.removeValue(forKey: modelID)
            }
        }
    }

    private nonisolated static func runCancellableDetached<T: Sendable>(
        priority: TaskPriority = .utility,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let detached = Task.detached(priority: priority) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    private nonisolated static func atomicReplaceItem(
        at targetURL: URL,
        with stagingURL: URL,
        trashParent: URL
    ) throws {
        let fm = FileManager.default
        var displacedURL: URL?
        if fm.fileExists(atPath: targetURL.path) {
            let trashURL = trashParent.appendingPathComponent(".trash-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: targetURL, to: trashURL)
            displacedURL = trashURL
        }
        do {
            try fm.moveItem(at: stagingURL, to: targetURL)
        } catch {
            if let displacedURL {
                try? fm.moveItem(at: displacedURL, to: targetURL)
            }
            throw error
        }
        if let displacedURL {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: displacedURL)
            }
        }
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
            try Task.checkCancellation()
            guard file.relativePath != "SHA256SUMS" else { continue }
            let fileURL = try ModelPathValidator.resolveSafeURL(baseDirectory: stagingDir, relativePath: file.relativePath)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                if file.isOptional { continue }
                throw ModelDownloadError.noModelFilesFound(descriptor.id)
            }

            let pinnedHash = file.expectedSHA256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let manifestHash = manifestHashes[file.relativePath]
            guard let expected = (pinnedHash?.isEmpty == false ? pinnedHash : nil) ?? manifestHash else {
                throw ModelDownloadError.missingChecksum(file: file.relativePath)
            }

            let actual = try SHA256Verifier.sha256Hex(of: fileURL)
            if actual != expected {
                throw ModelDownloadError.checksumMismatch(
                    file: file.relativePath,
                    expected: expected,
                    actual: actual
                )
            }
            if let manifestHash, manifestHash != actual {
                throw ModelDownloadError.checksumMismatch(
                    file: file.relativePath,
                    expected: manifestHash,
                    actual: actual
                )
            }
        }
    }

    private nonisolated static func isNeuralEngineBundleValid(
        bundleName: String,
        entries: [(path: String, hash: String)],
        in targetDir: URL
    ) throws -> Bool {
        let fm = FileManager.default
        let bundleDir = try ModelPathValidator.resolveSafeURL(baseDirectory: targetDir, relativePath: bundleName)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: bundleDir.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        guard !entries.isEmpty else { return false }

        for entry in entries {
            try Task.checkCancellation()
            let fileURL = try ModelPathValidator.resolveSafeURL(baseDirectory: targetDir, relativePath: entry.path)
            var entryIsDirectory: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &entryIsDirectory), !entryIsDirectory.boolValue else {
                return false
            }
            guard let actual = try? SHA256Verifier.sha256Hex(of: fileURL), actual == entry.hash else {
                return false
            }
        }
        return true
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
            let descriptorRequired = descriptor.files
                .filter { !$0.isOptional && $0.relativePath != "SHA256SUMS" }
                .map(\.relativePath)
            let requiredPaths = Array(Set(descriptorRequired + descriptor.runtime.requiredWeightFilenames))

            let allPresent = !requiredPaths.isEmpty && requiredPaths.allSatisfy { relativePath in
                guard let resolved = try? ModelPathValidator.resolveSafeURL(baseDirectory: targetDir, relativePath: relativePath) else {
                    return false
                }
                return fm.fileExists(atPath: resolved.path)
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
