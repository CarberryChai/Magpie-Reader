import Foundation
import Synchronization
import Testing
@testable import MagpieCore

private struct StubHTTPResponse: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let chunks: [Data]
    let redirectURL: URL?

    init(
        statusCode: Int = 200,
        headers: [String: String] = [:],
        chunks: [Data] = [],
        redirectURL: URL? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = chunks
        self.redirectURL = redirectURL
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlers = Mutex<[String: @Sendable (URLRequest) -> StubHTTPResponse]>([:])

    static func register(prefix: String, handler: @escaping @Sendable (URLRequest) -> StubHTTPResponse) {
        handlers.withLock { $0[prefix] = handler }
    }

    static func unregister(prefix: String) {
        handlers.withLock { _ = $0.removeValue(forKey: prefix) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.handlers.withLock { map -> (@Sendable (URLRequest) -> StubHTTPResponse)? in
            map.first(where: { url.absoluteString.contains($0.key) })?.value
        }
        guard let handler else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let stub = handler(request)
        if let redirectURL = stub.redirectURL {
            var headers = stub.headers
            headers["Location"] = redirectURL.absoluteString
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            var newRequest = URLRequest(url: redirectURL)
            if let auth = request.value(forHTTPHeaderField: "Authorization") {
                newRequest.setValue(auth, forHTTPHeaderField: "Authorization")
            }
            client?.urlProtocol(self, wasRedirectedTo: newRequest, redirectResponse: redirectResponse)
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: stub.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: stub.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in stub.chunks {
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

@Suite("ModelDownloader")
struct ModelDownloaderTests {
    // MARK: - H3: Host allowlist & redirect auth stripping

    @Test func attachesBearerTokenOnlyToHTTPSHuggingFaceHost() async throws {
        let token = "hf_secret_abc"
        let prefix = "auth-check-\(UUID().uuidString)"
        let seenAuth = Mutex<[String: String?]>([:])

        StubURLProtocol.register(prefix: prefix) { request in
            let url = request.url!
            let auth = request.value(forHTTPHeaderField: "Authorization")
            seenAuth.withLock { $0[url.absoluteString] = auth }
            let body = Data("ok".utf8)
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Length": "\(body.count)"],
                chunks: [body]
            )
        }
        defer { StubURLProtocol.unregister(prefix: prefix) }

        let client = URLSessionModelDownloadClient(session: makeStubSession())

        let hfHTTPS = URL(string: "https://huggingface.co/owner/repo/resolve/main/\(prefix)-a.gguf")!
        let hfHTTP = URL(string: "http://huggingface.co/owner/repo/resolve/main/\(prefix)-b.gguf")!
        let mirrorHTTPS = URL(string: "https://mirror.example.com/\(prefix)-c.gguf")!
        let spoofedHF = URL(string: "https://huggingface.co.evil.com/\(prefix)-d.gguf")!

        for url in [hfHTTPS, hfHTTP, mirrorHTTPS, spoofedHF] {
            let temp = try await client.downloadFile(from: url, bearerToken: token) { _ in }
            try? FileManager.default.removeItem(at: temp)
        }

        let headers = seenAuth.withLock { $0 }
        #expect(headers[hfHTTPS.absoluteString] == "Bearer \(token)")
        #expect(headers[hfHTTP.absoluteString] == .some(nil))
        #expect(headers[mirrorHTTPS.absoluteString] == .some(nil))
        #expect(headers[spoofedHF.absoluteString] == .some(nil))
    }

    @Test func stripsAuthorizationHeaderOnRedirectAwayFromHuggingFace() async throws {
        let prefix = "redir-check-\(UUID().uuidString)"
        let cdnURL = URL(string: "https://cdn-lfs.example.net/\(prefix)/weights.gguf")!
        let startURL = URL(string: "https://huggingface.co/owner/repo/resolve/main/\(prefix)/weights.gguf")!
        let seenAuth = Mutex<[String: String?]>([:])

        StubURLProtocol.register(prefix: prefix) { request in
            let url = request.url!
            let auth = request.value(forHTTPHeaderField: "Authorization")
            seenAuth.withLock { $0[url.host ?? ""] = auth }
            if url.host == "huggingface.co" {
                return StubHTTPResponse(statusCode: 302, redirectURL: cdnURL)
            }
            let body = Data("payload".utf8)
            return StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Length": "\(body.count)"],
                chunks: [body]
            )
        }
        defer { StubURLProtocol.unregister(prefix: prefix) }

        let client = URLSessionModelDownloadClient(session: makeStubSession())
        let temp = try await client.downloadFile(from: startURL, bearerToken: "hf_token") { _ in }
        defer { try? FileManager.default.removeItem(at: temp) }

        let headers = seenAuth.withLock { $0 }
        #expect(headers["huggingface.co"] == "Bearer hf_token")
        #expect(headers["cdn-lfs.example.net"] == .some(nil))
    }

    // MARK: - H5 & M2: Truncation detection and chunked download

    @Test func failsOnTruncatedDownloadWithoutReportingCompletion() async throws {
        let prefix = "trunc-\(UUID().uuidString)"
        let url = URL(string: "https://mirror.example.com/\(prefix)/model.gguf")!
        let partialBody = Data(repeating: 0x41, count: 128)

        StubURLProtocol.register(prefix: prefix) { _ in
            StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Length": "4096"],
                chunks: [partialBody]
            )
        }
        defer { StubURLProtocol.unregister(prefix: prefix) }

        let reportedProgress = Mutex<[Double]>([])
        let client = URLSessionModelDownloadClient(session: makeStubSession())

        await #expect(
            throws: ModelDownloadError.incompleteDownload(url: url, expectedBytes: 4096, receivedBytes: 128)
        ) {
            _ = try await client.downloadFile(from: url, bearerToken: nil) { value in
                reportedProgress.withLock { $0.append(value) }
            }
        }

        let values = reportedProgress.withLock { $0 }
        #expect(!values.contains(1.0))
    }

    @Test func downloadsMultiChunkPayloadAndReportsCompletion() async throws {
        let prefix = "chunked-\(UUID().uuidString)"
        let url = URL(string: "https://mirror.example.com/\(prefix)/model.gguf")!
        let chunkA = Data(repeating: 0x11, count: 64 * 1024)
        let chunkB = Data(repeating: 0x22, count: 64 * 1024)
        let expected = chunkA + chunkB

        StubURLProtocol.register(prefix: prefix) { _ in
            StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Length": "\(expected.count)"],
                chunks: [chunkA, chunkB]
            )
        }
        defer { StubURLProtocol.unregister(prefix: prefix) }

        let reportedProgress = Mutex<[Double]>([])
        let client = URLSessionModelDownloadClient(session: makeStubSession())

        let tempURL = try await client.downloadFile(from: url, bearerToken: nil) { value in
            reportedProgress.withLock { $0.append(value) }
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let actual = try Data(contentsOf: tempURL)
        #expect(actual == expected)
        let progress = reportedProgress.withLock { $0 }
        #expect(progress.last == 1.0)
        #expect(progress.contains { $0 > 0.0 && $0 < 1.0 })
    }

    // MARK: - M2: Path traversal rejection and safe URL encoding

    @Test func rejectsUnsafeRelativePathsAndEscapes() throws {
        let baseDir = try TestEPUBFactory.makeTempDirectory(prefix: "magpie-path-val")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let unsafePaths = [
            "",
            "/etc/passwd",
            "../outside.gguf",
            "subdir/../../outside.gguf",
            "subdir/./file.gguf",
            "subdir//file.gguf",
            "subdir\\file.gguf",
            "subdir/",
            "bad\0file.gguf",
        ]

        for badPath in unsafePaths {
            #expect(throws: ModelDownloadError.invalidFilePath(badPath)) {
                _ = try ModelPathValidator.validateRelativePath(badPath)
            }
            #expect(throws: ModelDownloadError.invalidFilePath(badPath)) {
                _ = try ModelPathValidator.resolveSafeURL(baseDirectory: baseDir, relativePath: badPath)
            }
        }

        let safe = try ModelPathValidator.resolveSafeURL(
            baseDirectory: baseDir,
            relativePath: "nested/neutts-backbone-q8_0.gguf"
        )
        #expect(safe.path.hasPrefix(baseDir.standardizedFileURL.resolvingSymlinksInPath().path + "/"))
    }

    @Test func encodesSpecialCharactersAndNestedPathsInHuggingFaceTree() async throws {
        let repoName = "enc-\(UUID().uuidString.prefix(8))"
        let repoID = "community/\(repoName)"
        let json = """
        [
          {"type": "file", "path": "neutts-backbone-q8_0.gguf", "size": 100},
          {"type": "file", "path": "subdir/model v1 #2?raw=1%20.gguf", "size": 200},
          {"type": "file", "path": "SHA256SUMS", "size": 64},
          {"type": "directory", "path": "subdir"}
        ]
        """

        StubURLProtocol.register(prefix: repoName) { _ in
            StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(json.utf8)]
            )
        }
        defer { StubURLProtocol.unregister(prefix: repoName) }

        let client = URLSessionModelDownloadClient(session: makeStubSession())
        let specs = try await client.fetchHuggingFaceFiles(repoID: repoID, bearerToken: nil)

        #expect(specs.count == 3)
        #expect(specs.allSatisfy { !$0.isOptional })

        let specialSpec = try #require(specs.first(where: { $0.relativePath == "subdir/model v1 #2?raw=1%20.gguf" }))
        #expect(specialSpec.remoteURL.scheme == "https")
        #expect(specialSpec.remoteURL.host == "huggingface.co")
        #expect(specialSpec.remoteURL.query == nil)
        #expect(specialSpec.remoteURL.fragment == nil)
        #expect(specialSpec.remoteURL.absoluteString == "https://huggingface.co/\(repoID)/resolve/main/subdir/model%20v1%20%232%3Fraw=1%2520.gguf")
    }

    @Test func rejectsPathTraversalEntriesFromHuggingFaceTree() async throws {
        let repoName = "trav-\(UUID().uuidString.prefix(8))"
        let repoID = "community/\(repoName)"
        let json = """
        [
          {"type": "file", "path": "../escape.gguf", "size": 100}
        ]
        """

        StubURLProtocol.register(prefix: repoName) { _ in
            StubHTTPResponse(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(json.utf8)]
            )
        }
        defer { StubURLProtocol.unregister(prefix: repoName) }

        let client = URLSessionModelDownloadClient(session: makeStubSession())
        await #expect(throws: ModelDownloadError.invalidFilePath("../escape.gguf")) {
            _ = try await client.fetchHuggingFaceFiles(repoID: repoID, bearerToken: nil)
        }
    }

    @Test func rejectsInvalidHuggingFaceRepoIDs() async {
        let client = URLSessionModelDownloadClient(session: makeStubSession())
        let invalidIDs = [
            "onlyone",
            "a/b/c",
            "../repo",
            "owner/..",
            "owner/repo?foo=bar",
            "owner/repo#frag",
            "/owner/repo",
            "owner/repo/",
            "owner/bad repo",
        ]
        for repoID in invalidIDs {
            await #expect(throws: ModelDownloadError.invalidRepositoryID(repoID)) {
                _ = try await client.fetchHuggingFaceFiles(repoID: repoID, bearerToken: nil)
            }
        }
    }
}
