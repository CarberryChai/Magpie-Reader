import Foundation

public enum TTSRuntimeKind: String, Codable, Sendable, CaseIterable {
    case system
    case neuTTS

    public static let neuTTSBackboneFilename = "neutts-backbone-q8_0.gguf"
    public static let neuTTSDecoderFilename = "neutts-decoder-q8_0.gguf"

    public var displayName: String {
        switch self {
        case .system: "System Speech"
        case .neuTTS: "NeuTTS (GGUF)"
        }
    }

    /// Canonical weight files required in a local model directory for this runtime.
    public var requiredWeightFilenames: [String] {
        switch self {
        case .system:
            []
        case .neuTTS:
            [
                Self.neuTTSBackboneFilename,
                Self.neuTTSDecoderFilename,
            ]
        }
    }
}

public struct ModelFileSpec: Codable, Equatable, Hashable, Sendable {
    public let relativePath: String
    public let remoteURL: URL
    public let expectedSHA256: String?
    public let sizeBytes: Int64?
    public let isOptional: Bool

    public init(
        relativePath: String,
        remoteURL: URL,
        expectedSHA256: String? = nil,
        sizeBytes: Int64? = nil,
        isOptional: Bool = false
    ) {
        self.relativePath = relativePath
        self.remoteURL = remoteURL
        self.expectedSHA256 = expectedSHA256
        self.sizeBytes = sizeBytes
        self.isOptional = isOptional
    }
}

public struct TTSModelDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let summary: String
    public let runtime: TTSRuntimeKind
    public let repoID: String
    public let homepageURL: URL?
    public let isGated: Bool
    public let estimatedSizeMB: Int
    public let files: [ModelFileSpec]
    public let licenseSummary: String
    public let isBuiltIn: Bool

    public init(
        id: String,
        name: String,
        summary: String,
        runtime: TTSRuntimeKind,
        repoID: String,
        homepageURL: URL? = nil,
        isGated: Bool = false,
        estimatedSizeMB: Int = 0,
        files: [ModelFileSpec] = [],
        licenseSummary: String = "See repository license",
        isBuiltIn: Bool = false
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.runtime = runtime
        self.repoID = repoID
        self.homepageURL = homepageURL
        self.isGated = isGated
        self.estimatedSizeMB = estimatedSizeMB
        self.files = files
        self.licenseSummary = licenseSummary
        self.isBuiltIn = isBuiltIn
    }

    public var sanitizedDirectoryName: String {
        id.replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }
}

public enum NeuralEngineInstallState: Equatable, Sendable {
    case unavailable
    case idle
    case downloading(progress: Double)
    case ready
    case failed(String)

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

public enum ModelInstallState: Equatable, Sendable {
    case builtIn
    case notInstalled
    case downloading(progress: Double, currentFile: String)
    case verifying
    case installed(localDirectory: URL)
    case failed(String)

    public var isInstalledOrBuiltIn: Bool {
        switch self {
        case .builtIn, .installed: true
        default: false
        }
    }

    public var isBusy: Bool {
        switch self {
        case .downloading, .verifying: true
        default: false
        }
    }
}

public enum DefaultModelCatalog {
    public static let systemSpeechID = "system/apple-speech"
    public static let neuTTSMini1ID = "neuphonic/neutts-mini-1"

    public static let systemSpeech = TTSModelDescriptor(
        id: systemSpeechID,
        name: "System Speech",
        summary: "Built-in Apple speech synthesis. Works offline with zero model download.",
        runtime: .system,
        repoID: systemSpeechID,
        homepageURL: nil,
        isGated: false,
        estimatedSizeMB: 0,
        files: [],
        licenseSummary: "Included with OS",
        isBuiltIn: true
    )

    /// Note: Weight files target unpinned `resolve/main/` URLs and upstream SHA256 values are not
    /// hardcoded in this repository; pinning `expectedSHA256` requires pinning an upstream revision.
    /// `SHA256SUMS` is therefore required (non-optional) and every downloaded weight is verified against it.
    public static let neuTTSMini1 = TTSModelDescriptor(
        id: neuTTSMini1ID,
        name: "NeuTTS Mini 1",
        summary: "Lightweight multilingual local TTS model (9 languages, 24 kHz streaming). Automatically enables Apple Neural Engine acceleration on supported Apple Silicon (~81 MB CPU + ~120 MB ANE).",
        runtime: .neuTTS,
        repoID: neuTTSMini1ID,
        homepageURL: URL(string: "https://huggingface.co/neuphonic/neutts-mini-1"),
        isGated: true,
        estimatedSizeMB: 81,
        files: TTSRuntimeKind.neuTTS.requiredWeightFilenames.map { filename in
            ModelFileSpec(
                relativePath: filename,
                remoteURL: URL(string: "https://huggingface.co/neuphonic/neutts-mini-1/resolve/main/\(filename)")!
            )
        } + [
            ModelFileSpec(
                relativePath: "SHA256SUMS",
                remoteURL: URL(string: "https://huggingface.co/neuphonic/neutts-mini-1/resolve/main/SHA256SUMS")!,
                isOptional: false
            ),
        ],
        licenseSummary: "NeuTTS Open License 1.1",
        isBuiltIn: false
    )

    public static let all: [TTSModelDescriptor] = [systemSpeech, neuTTSMini1]
}
