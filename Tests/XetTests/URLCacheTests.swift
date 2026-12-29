import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import Xet

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A URL cache keeps a request's headers and the response in a file as plain text,
/// so tokens and presigned URLs must not reach one.
@Suite("URL Cache Tests", .timeLimit(.minutes(2)))
struct URLCacheTests {
    private static let fileID = String(repeating: "a", count: 64)

    /// - Parameter isStored: Whether the cache already has a response for the URL,
    ///   which version 1.1.2 and earlier could leave.
    @Test(arguments: ["new-hub-token", nil], [false, true])
    func tokenRequestIsNotStored(hubToken: String?, isStored: Bool) async throws {
        try await withCacheFixture(isStored: isStored, path: "token") { session, url, server in
            let provider = XetDownloader.TokenProvider(urlSession: session, retryPolicy: RetryPolicy(maxRetries: 0))
            let info = try await provider.connectionInfo(for: url, hubToken: hubToken)
            #expect(info.accessToken == "new-access-token")
            #expect(server.lastHeaders?.first(name: "Authorization") == hubToken.map { "Bearer \($0)" })
        }
    }

    @Test(arguments: [XetVersion.v1, .v2], [false, true])
    func reconstructionRequestIsNotStored(version: XetVersion, isStored: Bool) async throws {
        let path = "\(version.rawValue)/reconstructions/\(Self.fileID)"
        try await withCacheFixture(isStored: isStored, path: path, version: version) { session, url, server in
            let client = CASClient(urlSession: session, retryPolicy: RetryPolicy(maxRetries: 0))
            let response = try await client.reconstruction(
                of: Self.fileID,
                casURL: try #require(URL(string: "/", relativeTo: url)?.absoluteURL),
                accessToken: "new-access-token",
                byteRange: nil
            )
            #expect(response.fetchInfo["x"]?.first?.url == "https://example.com/xorb?signature=new-signature")
            #expect(server.lastHeaders?.first(name: "Authorization") == "Bearer new-access-token")
        }
    }

    typealias XetVersion = CASClient.ReconstructionAPIVersion

    /// Runs `body` with a session that has a URL cache,
    /// then checks that the cache has nothing from the requests and responses.
    private func withCacheFixture(
        isStored: Bool,
        path: String,
        version: XetVersion = .v2,
        _ body: (URLSession, URL, CacheFixtureServer) async throws -> Void
    ) async throws {
        let server = CacheFixtureServer(version: version)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let channel = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(server)
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let base = URL(string: "http://127.0.0.1:\(channel.localAddress!.port!)")!
        do {
            try await checkCache(isStored: isStored, base: base, path: path, server: server, body)
            try await channel.close()
            try await group.shutdownGracefully()
        } catch {
            try? await channel.close()
            try? await group.shutdownGracefully()
            throw error
        }
    }

    private func checkCache(
        isStored: Bool,
        base: URL,
        path: String,
        server: CacheFixtureServer,
        _ body: (URLSession, URL, CacheFixtureServer) async throws -> Void
    ) async throws {
        let url = base.appendingPathComponent(path)
        #if canImport(FoundationNetworking)
            // FoundationNetworking has another initializer for the cache, and stores none of these responses.
            server.startNewAnswers()
            try await body(URLSession(configuration: .default), url, server)
        #else
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("URLCacheTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let configuration = URLSessionConfiguration.default
            configuration.urlCache = URLCache(
                memoryCapacity: 1_000_000,
                diskCapacity: 10_000_000,
                directory: directory
            )
            let session = URLSession(configuration: configuration)

            if isStored {
                var request = URLRequest(url: url)
                request.setValue("Bearer old-token", forHTTPHeaderField: "Authorization")
                _ = try await session.data(for: request)
                let contents = try await storedContents(of: directory, session: session, base: base)
                #expect(contents.range(of: Data("old-token".utf8)) != nil)
            }

            server.startNewAnswers()
            try await body(session, url, server)
        #endif

        // The body's request is the last one, because a marker request comes after it.
        #expect(server.lastHeaders?["Cache-Control"].contains("no-store") == true)

        #if !canImport(FoundationNetworking)
            let contents = try await storedContents(of: directory, session: session, base: base)
            for secret in ["new-hub-token", "new-access-token", "new-signature"] {
                #expect(contents.range(of: Data(secret.utf8)) == nil, "The cache has \(secret).")
            }
        #endif
    }

    #if !canImport(FoundationNetworking)
        /// Returns every byte in the cache's files, once all earlier responses are in them.
        ///
        /// `URLSession` writes responses in the background and in any order,
        /// so this waits for a response of its own, and then until the files stop changing.
        private func storedContents(of directory: URL, session: URLSession, base: URL) async throws -> Data {
            let marker = "marker-\(UUID().uuidString)"
            _ = try await session.data(for: URLRequest(url: base.appendingPathComponent(marker)))
            var contents = Data()
            while true {
                try await Task.sleep(nanoseconds: 1_000_000_000)
                var latest = Data()
                let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
                while let file = files?.nextObject() as? URL {
                    // A directory has no contents, and the cache can remove a file at any time.
                    if let data = try? Data(contentsOf: file) { latest.append(data) }
                }
                if latest == contents, latest.range(of: Data(marker.utf8)) != nil { return latest }
                contents = latest
            }
        }
    #endif
}

/// Answers token and reconstruction requests with an entity tag, like the Hub.
///
/// Its first answers have other secrets than the later ones, but the same entity tag.
private final class CacheFixtureServer: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let version: CASClient.ReconstructionAPIVersion
    private let lock = NSLock()
    private var headers: HTTPHeaders?
    private var prefix = "old"

    init(version: CASClient.ReconstructionAPIVersion) {
        self.version = version
    }

    /// The headers of the last request.
    var lastHeaders: HTTPHeaders? { lock.withLock { headers } }

    func startNewAnswers() {
        lock.withLock { prefix = "new" }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let request) = unwrapInboundIn(data) else { return }
        let prefix = lock.withLock {
            headers = request.headers
            return self.prefix
        }
        var status = HTTPResponseStatus.ok
        var body = Data("{}".utf8)
        let url = "https://example.com/xorb?signature=\(prefix)-signature"
        if request.uri == "/token" {
            body = Data(
                """
                {"accessToken":"\(prefix)-access-token","exp":4102444800,"casUrl":"https://example.com"}
                """.utf8
            )
        } else if request.uri.hasPrefix("/v2/reconstructions/") {
            let reconstruction = CASClient.ReconstructionResponseV2(
                offsetIntoFirstRange: 0,
                terms: [],
                xorbs: ["x": [.init(url: url, ranges: [.init(chunks: 0 ..< 1, bytes: 0 ... 11)])]]
            )
            body = try! JSONEncoder().encode(reconstruction)
            if version == .v1 { status = .notFound }
        } else if request.uri.hasPrefix("/v1/reconstructions/") {
            let reconstruction = CASClient.ReconstructionResponse(
                offsetIntoFirstRange: 0,
                terms: [],
                fetchInfo: ["x": [.init(url: url, range: 0 ..< 1, urlRange: 0 ... 11)]]
            )
            body = try! JSONEncoder().encode(reconstruction)
        }
        if status == .ok, request.headers.contains(name: "If-None-Match") {
            status = .notModified
            body = Data()
        }

        var responseHeaders = HTTPHeaders([("ETag", "\"etag\""), ("Content-Type", "application/json")])
        if status != .notModified { responseHeaders.add(name: "Content-Length", value: "\(body.count)") }
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: responseHeaders)
        context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: body)))), promise: nil)
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
    }
}
