import CryptoKit
import Foundation
import Synchronization

public enum ModelDownloadError: Error, LocalizedError, Equatable, Sendable {
    case authenticationRequired(repoURL: URL?)
    case httpError(statusCode: Int, url: URL)
    case incompleteDownload(url: URL, expectedBytes: Int64, receivedBytes: Int64)
    case checksumMismatch(file: String, expected: String, actual: String)
    case missingChecksum(file: String)
    case invalidRepositoryID(String)
    case noModelFilesFound(String)
    case missingRequiredFiles(repoID: String, missingFiles: [String])
    case invalidMirrorURL(String)
    case invalidFilePath(String)

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired(let repoURL):
            if let repoURL {
                String(localized: "Access denied (401/403). Accept the model terms at \(repoURL.absoluteString) and configure a Hugging Face Read token in Settings.", bundle: .main)
            } else {
                String(localized: "Access denied (401/403). Configure a valid Hugging Face Read token in Settings.", bundle: .main)
            }
        case .httpError(let statusCode, let url):
            String(localized: "Download failed with HTTP \(statusCode) for \(url.lastPathComponent).", bundle: .main)
        case .incompleteDownload(let url, let expectedBytes, let receivedBytes):
            String(localized: "Download truncated for \(url.lastPathComponent) (received \(receivedBytes) of \(expectedBytes) bytes).", bundle: .main)
        case .checksumMismatch(let file, let expected, let actual):
            String(localized: "SHA256 mismatch for \(file). Expected \(String(expected.prefix(12)))..., got \(String(actual.prefix(12)))...", bundle: .main)
        case .missingChecksum(let file):
            String(localized: "Missing SHA256 checksum for \(file). Ensure SHA256SUMS is present and covers all model files.", bundle: .main)
        case .invalidRepositoryID(let repoID):
            String(localized: "Invalid Hugging Face repository ID '\(repoID)'. Use the format owner/repo.", bundle: .main)
        case .noModelFilesFound(let repoID):
            String(localized: "No .gguf model files were found in \(repoID).", bundle: .main)
        case .missingRequiredFiles(let repoID, let missingFiles):
            String(localized: "Repository '\(repoID)' is missing required NeuTTS files: \(missingFiles.joined(separator: ", ")).", bundle: .main)
        case .invalidMirrorURL(let raw):
            String(localized: "Invalid mirror base URL '\(raw)'. Use an https:// URL without credentials, query, or fragment.", bundle: .main)
        case .invalidFilePath(let path):
            String(localized: "Invalid or unsafe model file path '\(path)'.", bundle: .main)
        }
    }
}

public enum ModelPathValidator {
    private static let pathSegmentAllowedCharacters: CharacterSet =
        CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    private static let repoIdentifierAllowedCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
    )

    /// Validates that `relativePath` is strictly relative, contains no backslashes, control characters,
    /// empty segments, `.` or `..` segments, and returns its validated path segments.
    public static func validateRelativePath(_ relativePath: String) throws -> [String] {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.hasSuffix("/"),
              !relativePath.contains("\\"),
              !relativePath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw ModelDownloadError.invalidFilePath(relativePath)
        }

        let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty else {
            throw ModelDownloadError.invalidFilePath(relativePath)
        }
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != ".." else {
                throw ModelDownloadError.invalidFilePath(relativePath)
            }
        }
        return segments
    }

    /// Resolves `relativePath` inside `baseDirectory` and verifies the resulting URL does not escape `baseDirectory`.
    public static func resolveSafeURL(baseDirectory: URL, relativePath: String) throws -> URL {
        let segments = try validateRelativePath(relativePath)
        let resolvedBase = baseDirectory.standardizedFileURL.resolvingSymlinksInPath()
        var target = resolvedBase
        for segment in segments {
            target.appendPathComponent(segment, isDirectory: false)
        }
        let resolvedTarget = target.standardizedFileURL
        let basePath = resolvedBase.path.hasSuffix("/") ? resolvedBase.path : resolvedBase.path + "/"
        guard resolvedTarget.path.hasPrefix(basePath) else {
            throw ModelDownloadError.invalidFilePath(relativePath)
        }
        return resolvedTarget
    }

    /// Appends a validated relative path onto a base HTTP(S) URL with per-segment percent encoding.
    public static func appendRelativePath(_ relativePath: String, to baseURL: URL) throws -> URL {
        let segments = try validateRelativePath(relativePath)
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw ModelDownloadError.invalidFilePath(relativePath)
        }
        let existingPath = components.percentEncodedPath
        let prefix: String
        if existingPath.isEmpty {
            prefix = ""
        } else if existingPath.hasSuffix("/") {
            prefix = String(existingPath.dropLast())
        } else {
            prefix = existingPath
        }
        let encodedSegments = try segments.map { segment -> String in
            guard let encoded = segment.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowedCharacters) else {
                throw ModelDownloadError.invalidFilePath(relativePath)
            }
            return encoded
        }
        components.percentEncodedPath = prefix + "/" + encodedSegments.joined(separator: "/")
        guard let url = components.url else {
            throw ModelDownloadError.invalidFilePath(relativePath)
        }
        return url
    }

    /// Validates a Hugging Face `owner/repo` identifier.
    public static func validateHuggingFaceRepoID(_ repoID: String) throws -> (owner: String, repo: String) {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else {
            throw ModelDownloadError.invalidRepositoryID(repoID)
        }
        for part in parts {
            guard !part.isEmpty,
                  part != ".",
                  part != "..",
                  part.unicodeScalars.allSatisfy({ repoIdentifierAllowedCharacters.contains($0) }) else {
                throw ModelDownloadError.invalidRepositoryID(repoID)
            }
        }
        return (parts[0], parts[1])
    }
}

public protocol ModelDownloadClient: Sendable {
    func downloadFile(
        from url: URL,
        bearerToken: String?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL

    func fetchHuggingFaceFiles(
        repoID: String,
        bearerToken: String?
    ) async throws -> [ModelFileSpec]
}

public struct URLSessionModelDownloadClient: ModelDownloadClient {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Returns true only for `https://huggingface.co` (standard port, no userinfo).
    public static func shouldAttachHuggingFaceAuth(for url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "huggingface.co",
              url.port == nil || url.port == 443,
              url.user == nil,
              url.password == nil else {
            return false
        }
        return true
    }

    public func downloadFile(
        from url: URL,
        bearerToken: String?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()

        var request = URLRequest(url: url)
        if let token = bearerToken, !token.isEmpty, Self.shouldAttachHuggingFaceAuth(for: url) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let downloadTask = session.downloadTask(with: request)
        let bridge = DownloadTaskBridge(onProgress: onProgress)
        downloadTask.delegate = bridge

        let tempURL: URL
        let response: URLResponse
        do {
            (tempURL, response) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    bridge.attach(continuation: continuation)
                    downloadTask.resume()
                }
            } onCancel: {
                downloadTask.cancel()
            }
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        }

        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        try Task.checkCancellation()
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ModelDownloadError.httpError(statusCode: -1, url: url)
        }
        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            throw ModelDownloadError.authenticationRequired(repoURL: Self.inferHuggingFaceRepoURL(from: url))
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw ModelDownloadError.httpError(statusCode: httpResponse.statusCode, url: url)
        }

        let expectedLength = httpResponse.expectedContentLength
        let attributes = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let bytesWritten = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        if expectedLength > 0 && bytesWritten != expectedLength {
            throw ModelDownloadError.incompleteDownload(
                url: url,
                expectedBytes: expectedLength,
                receivedBytes: bytesWritten
            )
        }

        succeeded = true
        onProgress(1.0)
        return tempURL
    }

    public func fetchHuggingFaceFiles(
        repoID: String,
        bearerToken: String?
    ) async throws -> [ModelFileSpec] {
        let (owner, repo) = try ModelPathValidator.validateHuggingFaceRepoID(repoID)
        let normalizedRepo = "\(owner)/\(repo)"

        var apiComponents = URLComponents()
        apiComponents.scheme = "https"
        apiComponents.host = "huggingface.co"
        apiComponents.path = "/api/models/\(owner)/\(repo)/tree/main"
        apiComponents.queryItems = [URLQueryItem(name: "recursive", value: "true")]
        guard let apiURL = apiComponents.url else {
            throw ModelDownloadError.invalidRepositoryID(repoID)
        }

        var request = URLRequest(url: apiURL)
        if let token = bearerToken, !token.isEmpty, Self.shouldAttachHuggingFaceAuth(for: apiURL) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let delegate = RedirectAuthStripper()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: delegate)
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ModelDownloadError.httpError(statusCode: -1, url: apiURL)
        }
        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            var repoComponents = URLComponents()
            repoComponents.scheme = "https"
            repoComponents.host = "huggingface.co"
            repoComponents.path = "/\(owner)/\(repo)"
            throw ModelDownloadError.authenticationRequired(repoURL: repoComponents.url)
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw ModelDownloadError.httpError(statusCode: httpResponse.statusCode, url: apiURL)
        }

        struct HFEntry: Decodable {
            let type: String?
            let path: String
            let size: Int64?
        }

        var resolveBaseComponents = URLComponents()
        resolveBaseComponents.scheme = "https"
        resolveBaseComponents.host = "huggingface.co"
        resolveBaseComponents.path = "/\(owner)/\(repo)/resolve/main"
        guard let resolveBaseURL = resolveBaseComponents.url else {
            throw ModelDownloadError.invalidRepositoryID(repoID)
        }

        let entries = try JSONDecoder().decode([HFEntry].self, from: data)
        var specs: [ModelFileSpec] = []
        for entry in entries where entry.type == "file" {
            let lower = entry.path.lowercased()
            let isGGUF = lower.hasSuffix(".gguf")
            let isSums = entry.path == "SHA256SUMS"
            guard isGGUF || isSums else { continue }

            // Validate relative path strictly and encode each path segment safely.
            let downloadURL = try ModelPathValidator.appendRelativePath(entry.path, to: resolveBaseURL)
            specs.append(
                ModelFileSpec(
                    relativePath: entry.path,
                    remoteURL: downloadURL,
                    expectedSHA256: nil,
                    sizeBytes: entry.size,
                    isOptional: false
                )
            )
        }

        guard specs.contains(where: { $0.relativePath != "SHA256SUMS" }) else {
            throw ModelDownloadError.noModelFilesFound(normalizedRepo)
        }
        return specs
    }

    private static func inferHuggingFaceRepoURL(from url: URL) -> URL? {
        guard shouldAttachHuggingFaceAuth(for: url) else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 2 else { return nil }
        var repoComponents = URLComponents()
        repoComponents.scheme = "https"
        repoComponents.host = "huggingface.co"
        repoComponents.path = "/\(components[0])/\(components[1])"
        return repoComponents.url
    }
}

/// Strips Authorization headers on any redirect away from `https://huggingface.co`.
private final class RedirectAuthStripper: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        Self.sanitizeRedirect(request, originalRequest: task.originalRequest)
    }

    static func sanitizeRedirect(_ request: URLRequest, originalRequest: URLRequest?) -> URLRequest {
        var redirected = request
        if let redirectedURL = redirected.url,
           !URLSessionModelDownloadClient.shouldAttachHuggingFaceAuth(for: redirectedURL) {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        } else if redirected.url?.host?.lowercased() != originalRequest?.url?.host?.lowercased()
            || redirected.url?.scheme?.lowercased() != originalRequest?.url?.scheme?.lowercased() {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }
}

/// Bridges `URLSessionDownloadTask` into Swift concurrency with native disk streaming, chunked
/// progress callbacks, redirect auth stripping, and race-free cancellation/completion handling.
private final class DownloadTaskBridge: NSObject, URLSessionDownloadDelegate, Sendable {
    private struct State {
        var continuation: CheckedContinuation<(URL, URLResponse), Error>?
        var pendingResult: Result<(URL, URLResponse), Error>?
        var downloadedTempURL: URL?
        var fileMoveError: Error?
        var lastReportedProgress: Double = -1
        var isCompleted = false
    }

    private let onProgress: (@Sendable (Double) -> Void)?
    private let state = Mutex<State>(State())

    init(onProgress: (@Sendable (Double) -> Void)? = nil) {
        self.onProgress = onProgress
    }

    func attach(continuation: CheckedContinuation<(URL, URLResponse), Error>) {
        let immediate = state.withLock { s -> Result<(URL, URLResponse), Error>? in
            if let result = s.pendingResult {
                s.pendingResult = nil
                return result
            }
            s.continuation = continuation
            return nil
        }
        if let immediate {
            continuation.resume(with: immediate)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        RedirectAuthStripper.sanitizeRedirect(request, originalRequest: task.originalRequest)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let onProgress, totalBytesExpectedToWrite > 0 else { return }
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            return
        }
        // Cap intermediate updates below 1.0 so 1.0 is reported only after status & length validation succeed.
        let progress = min(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0.99)
        let shouldReport = state.withLock { s -> Bool in
            if progress - s.lastReportedProgress >= 0.01 {
                s.lastReportedProgress = progress
                return true
            }
            return false
        }
        if shouldReport {
            onProgress(progress)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let destURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("magpie-dl-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: destURL)
            state.withLock { $0.downloadedTempURL = destURL }
        } catch {
            state.withLock { $0.fileMoveError = error }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let (continuation, result, orphanTemp): (CheckedContinuation<(URL, URLResponse), Error>?, Result<(URL, URLResponse), Error>, URL?) = state.withLock { s in
            guard !s.isCompleted else {
                let orphan = s.downloadedTempURL
                s.downloadedTempURL = nil
                return (nil, .failure(URLError(.unknown)), orphan)
            }
            s.isCompleted = true
            let temp = s.downloadedTempURL
            s.downloadedTempURL = nil
            let moveError = s.fileMoveError

            let resolved: Result<(URL, URLResponse), Error>
            var cleanupURL: URL?
            if let error {
                cleanupURL = temp
                resolved = .failure(error)
            } else if let moveError {
                cleanupURL = temp
                resolved = .failure(moveError)
            } else if let temp, let response = task.response {
                resolved = .success((temp, response))
            } else {
                cleanupURL = temp
                resolved = .failure(URLError(.unknown))
            }

            if let cont = s.continuation {
                s.continuation = nil
                return (cont, resolved, cleanupURL)
            } else {
                s.pendingResult = resolved
                return (nil, resolved, cleanupURL)
            }
        }

        if let orphanTemp {
            try? FileManager.default.removeItem(at: orphanTemp)
        }
        continuation?.resume(with: result)
    }
}

public enum SHA256Verifier {
    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: data)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Parses standard sha256sum lines: "<64-hex>  <filename>" or "<64-hex> *<filename>".
    public static func parseManifest(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard hash.count == 64, hash.allSatisfy(\.isHexDigit) else { continue }
            var name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            if name.hasPrefix("./") {
                name.removeFirst(2)
            }
            result[name] = hash
        }
        return result
    }
}
