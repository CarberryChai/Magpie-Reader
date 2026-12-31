import CryptoKit
import Foundation

public enum ModelDownloadError: Error, LocalizedError, Equatable, Sendable {
    case authenticationRequired(repoURL: URL?)
    case httpError(statusCode: Int, url: URL)
    case checksumMismatch(file: String, expected: String, actual: String)
    case invalidRepositoryID(String)
    case noModelFilesFound(String)
    case invalidMirrorURL(String)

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
        case .checksumMismatch(let file, let expected, let actual):
            String(localized: "SHA256 mismatch for \(file). Expected \(String(expected.prefix(12)))..., got \(String(actual.prefix(12)))...", bundle: .main)
        case .invalidRepositoryID(let repoID):
            String(localized: "Invalid Hugging Face repository ID '\(repoID)'. Use the format owner/repo.", bundle: .main)
        case .noModelFilesFound(let repoID):
            String(localized: "No .gguf model files were found in \(repoID).", bundle: .main)
        case .invalidMirrorURL(let raw):
            String(localized: "Invalid mirror base URL '\(raw)'.", bundle: .main)
        }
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

    public func downloadFile(
        from url: URL,
        bearerToken: String?,
        onProgress: @Sendable @escaping (Double) -> Void
    ) async throws -> URL {
        var request = URLRequest(url: url)
        if let token = bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let delegate = RedirectAuthStripper()
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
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
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("magpie-dl-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tempURL)
        defer { try? handle.close() }

        var chunk = Data()
        chunk.reserveCapacity(64 * 1024)
        var bytesWritten: Int64 = 0
        var lastReportedProgress: Double = -1

        do {
            for try await byte in bytes {
                try Task.checkCancellation()
                chunk.append(byte)
                if chunk.count >= 64 * 1024 {
                    try handle.write(contentsOf: chunk)
                    bytesWritten += Int64(chunk.count)
                    chunk.removeAll(keepingCapacity: true)
                    if expectedLength > 0 {
                        let progress = min(Double(bytesWritten) / Double(expectedLength), 1.0)
                        if progress - lastReportedProgress >= 0.01 {
                            lastReportedProgress = progress
                            onProgress(progress)
                        }
                    }
                }
            }
            if !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
                bytesWritten += Int64(chunk.count)
            }
            onProgress(1.0)
            return tempURL
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    public func fetchHuggingFaceFiles(
        repoID: String,
        bearerToken: String?
    ) async throws -> [ModelFileSpec] {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            throw ModelDownloadError.invalidRepositoryID(repoID)
        }

        guard let apiURL = URL(string: "https://huggingface.co/api/models/\(trimmed)/tree/main") else {
            throw ModelDownloadError.invalidRepositoryID(repoID)
        }
        var request = URLRequest(url: apiURL)
        if let token = bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let delegate = RedirectAuthStripper()
        let (data, response) = try await session.data(for: request, delegate: delegate)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ModelDownloadError.httpError(statusCode: -1, url: apiURL)
        }
        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
            throw ModelDownloadError.authenticationRequired(repoURL: URL(string: "https://huggingface.co/\(trimmed)"))
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw ModelDownloadError.httpError(statusCode: httpResponse.statusCode, url: apiURL)
        }

        struct HFEntry: Decodable {
            let type: String?
            let path: String
            let size: Int64?
        }

        let entries = try JSONDecoder().decode([HFEntry].self, from: data)
        var specs: [ModelFileSpec] = []
        for entry in entries where entry.type == "file" {
            let lower = entry.path.lowercased()
            let isGGUF = lower.hasSuffix(".gguf")
            let isSums = entry.path == "SHA256SUMS"
            guard isGGUF || isSums else { continue }
            guard let downloadURL = URL(string: "https://huggingface.co/\(trimmed)/resolve/main/\(entry.path)") else {
                continue
            }
            specs.append(
                ModelFileSpec(
                    relativePath: entry.path,
                    remoteURL: downloadURL,
                    expectedSHA256: nil,
                    sizeBytes: entry.size,
                    isOptional: isSums
                )
            )
        }

        guard specs.contains(where: { !$0.isOptional }) else {
            throw ModelDownloadError.noModelFilesFound(trimmed)
        }
        return specs
    }

    private static func inferHuggingFaceRepoURL(from url: URL) -> URL? {
        guard url.host == "huggingface.co" else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count >= 2 else { return nil }
        return URL(string: "https://huggingface.co/\(components[0])/\(components[1])")
    }
}

/// Drops Authorization headers when redirects cross hosts (e.g. huggingface.co to CDN storage).
private final class RedirectAuthStripper: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        var redirected = request
        if redirected.url?.host != task.originalRequest?.url?.host
            || redirected.url?.scheme != task.originalRequest?.url?.scheme {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        return redirected
    }
}

public enum SHA256Verifier {
    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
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
            guard hash.count == 64 else { continue }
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
