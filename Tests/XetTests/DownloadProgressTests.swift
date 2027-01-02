import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import Xet

@Suite("Download Progress Tests")
struct DownloadProgressTests {
    private static let fileID = String(repeating: "a", count: 64)

    @Test func memoryDownloadCountsOutputAndReusesChunks() async throws {
        try await withFixture { downloader, requests in
            let progress = ProgressRecorder()
            let data = try await downloader.data(for: Self.fileID, progress: progress.record)

            #expect(data == Data("aaaaBBBBaaaa".utf8))
            #expect(progress.values.first == .init(completed: 4, total: 12))
            #expect(progress.values.last == .init(completed: 12, total: 12))
            #expect(progress.values.filter { $0.completed == $0.total }.count == 1)
            #expect(requests.count(for: "/a") == 1)
            #expect(requests.count(for: "/b") == 1)
            #expect(progress.values.map(\.completed) == progress.values.map(\.completed).sorted())
        }
    }

    @Test(arguments: [false, true])
    func diskDownloadCompletesAfterOutputIsAvailable(existingFile: Bool) async throws {
        try await withFixture { downloader, requests in
            let directory = try makeDownloadDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appendingPathComponent("output")
            let original = Data("previous download".utf8)
            if existingFile { try original.write(to: destination) }
            let progress = ProgressRecorder()
            let written = try await downloader.download(Self.fileID, to: destination) { completed, total in
                progress.record(completed, total)
                if completed == total {
                    #expect((try? Data(contentsOf: destination)) == Data("aaaaBBBBaaaa".utf8))
                } else if existingFile {
                    #expect((try? Data(contentsOf: destination)) == original)
                } else {
                    #expect(!FileManager.default.fileExists(atPath: destination.path))
                }
            }

            #expect(written == 12)
            #expect(progress.values.first == .init(completed: 4, total: 12))
            #expect(progress.values.last == .init(completed: written, total: written))
            #expect(progress.values.filter { $0.completed == $0.total }.count == 1)
            // One fetch serves both terms that reference xorb "a".
            #expect(requests.count(for: "/a") == 1)
        }
    }

    @Test func diskDownloadWritesTermsOutOfOrder() async throws {
        try await withFixture(
            hashes: ["b", "a"],
            delayB: .milliseconds(250),
            maxConcurrentFetches: 2
        ) { downloader, requests in
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: destination) }
            let progress = ProgressRecorder()
            let written = try await downloader.download(Self.fileID, to: destination) { completed, total in
                if progress.values.isEmpty {
                    // The second term is on disk before the first term's response arrives.
                    #expect(requests.responseCount(for: "/b") == 0)
                }
                progress.record(completed, total)
            }

            #expect(written == 8)
            #expect(progress.values.first == .init(completed: 4, total: 8))
            #expect(progress.values.last == .init(completed: 8, total: 8))
            let fileData = try Data(contentsOf: destination)
            #expect(fileData == Data("BBBBaaaa".utf8))
            #expect(try await downloader.data(for: Self.fileID) == fileData)
        }
    }

    @Test func partialDownloadExcludesSkippedAndTruncatedBytes() async throws {
        try await withFixture(offset: 2) { downloader, _ in
            let progress = ProgressRecorder()
            let data = try await downloader.data(for: Self.fileID, byteRange: 2 ..< 8, progress: progress.record)

            #expect(data == Data("aaBBBB".utf8))
            #expect(progress.values.first == .init(completed: 2, total: 6))
            #expect(progress.values.last == .init(completed: 6, total: 6))
        }
    }

    @Test func partialDiskDownloadExcludesSkippedAndTruncatedBytes() async throws {
        try await withFixture(offset: 2) { downloader, requests in
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: destination) }
            let progress = ProgressRecorder()
            let written = try await downloader.download(
                Self.fileID,
                byteRange: 2 ..< 8,
                to: destination,
                progress: progress.record
            )

            #expect(written == 6)
            #expect(try Data(contentsOf: destination) == Data("aaBBBB".utf8))
            #expect(progress.values.first == .init(completed: 2, total: 6))
            #expect(progress.values.last == .init(completed: 6, total: 6))
            #expect(requests.count(for: "/a") == 1)
        }
    }

    @Test func shortAndEmptyDownloadsComplete() async throws {
        try await withFixture { downloader, requests in
            let shortProgress = ProgressRecorder()
            let data = try await downloader.data(for: Self.fileID, byteRange: 0 ..< 1, progress: shortProgress.record)
            #expect(data == Data("a".utf8))
            #expect(shortProgress.values == [.init(completed: 1, total: 1)])

            let requestCount = requests.total
            let emptyProgress = ProgressRecorder()
            let empty = try await downloader.data(for: Self.fileID, byteRange: 5 ..< 5, progress: emptyProgress.record)
            #expect(empty.isEmpty)
            #expect(emptyProgress.values == [.init(completed: 0, total: 0)])

            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: destination) }
            try Data("previous download".utf8).write(to: destination)
            let written = try await downloader.download(
                Self.fileID,
                byteRange: 5 ..< 5,
                to: destination,
                progress: emptyProgress.record
            )
            #expect(written == 0)
            #expect(try Data(contentsOf: destination).isEmpty)
            #expect(emptyProgress.values.count == 2)
            #expect(requests.total == requestCount)
        }
    }

    @Test func failedFetchReportsStatusCodeAndURL() async throws {
        try await withFixture(failingBAttempts: .max, bFailureStatus: .forbidden) { downloader, requests in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .fetchFailed)
            #expect(error?.statusCode == 403)
            #expect(error?.url?.path == "/b")
            // 403 isn't retryable.
            #expect(requests.count(for: "/b") == 1)
        }
    }

    @Test(arguments: [false, true])
    func retryableFetchFailureIsRetried(writeToDisk: Bool) async throws {
        try await withFixture(failingBAttempts: 1) { downloader, requests in
            let progress = ProgressRecorder()
            let data: Data
            if writeToDisk {
                let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: destination) }
                try await downloader.download(Self.fileID, to: destination, progress: progress.record)
                data = try Data(contentsOf: destination)
            } else {
                data = try await downloader.data(for: Self.fileID, progress: progress.record)
            }

            #expect(data == Data("aaaaBBBBaaaa".utf8))
            #expect(requests.count(for: "/b") == 2)
            #expect(progress.values.last == .init(completed: 12, total: 12))
            #expect(progress.values.filter { $0.completed == $0.total }.count == 1)
        }
    }

    @Test func exhaustedRetriesReportLastFailure() async throws {
        try await withFixture(failingBAttempts: .max) { downloader, requests in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .fetchFailed)
            #expect(error?.statusCode == 500)
            // The first attempt and the fixture's 2 retries.
            #expect(requests.count(for: "/b") == 3)
        }
    }

    @Test func tokenAndReconstructionFailuresAreRetried() async throws {
        try await withFixture(failingTokenAttempts: 1, failingReconstructionAttempts: 2) { downloader, requests in
            let data = try await downloader.data(for: Self.fileID)
            #expect(data == Data("aaaaBBBBaaaa".utf8))
            #expect(requests.count(for: "/token") == 2)
            #expect(requests.count(for: "/v2/reconstructions/\(Self.fileID)") == 3)
        }
    }

    @Test func invalidChunkHeaderThrowsInvalidChunkData() async throws {
        try await withFixture(corruption: .header) { downloader, _ in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .invalidChunkData)
            #expect(error?.underlyingError as? XorbError == .unsupportedVersion(9))
        }
    }

    @Test func invalidLZ4PayloadThrowsInvalidChunkData() async throws {
        try await withFixture(corruption: .lz4Payload) { downloader, _ in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .invalidChunkData)
            #expect(error?.underlyingError is LZ4Error)
        }
    }

    @Test func unreachableCASThrowsTransportFailed() async throws {
        try await withFixture(unreachable: .cas) { downloader, _ in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .transportFailed)
            #expect(error?.url?.port == 1)
            #expect(error?.underlyingError is URLError)
        }
    }

    @Test func unreachableXorbHostThrowsTransportFailed() async throws {
        try await withFixture(unreachable: .xorbs) { downloader, _ in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .transportFailed)
            #expect(error?.url?.port == 1)
            #expect(error?.underlyingError != nil)
        }
    }

    @Test func droppedXorbConnectionThrowsTransportFailed() async throws {
        try await withFixture(dropsXorbConnection: true) { downloader, requests in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .transportFailed)
            #expect(error?.url?.path == "/a")
            #expect(error?.underlyingError != nil)
            #expect(requests.count(for: "/a") == 3)
        }
    }

    @Test func emptyReconstructionCompletes() async throws {
        try await withFixture(hashes: []) { downloader, _ in
            let progress = ProgressRecorder()
            let data = try await downloader.data(for: Self.fileID, progress: progress.record)
            #expect(data.isEmpty)
            #expect(progress.values == [.init(completed: 0, total: 0)])
        }
    }

    @Test func invalidOutputLengthDoesNotReportCompletion() async throws {
        try await withFixture(unpackedLength: 8) { downloader, _ in
            let progress = ProgressRecorder()
            await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID, progress: progress.record)
            }
            #expect(progress.values.isEmpty)
        }
    }

    @Test func invalidDiskOutputPreservesDestination() async throws {
        try await withFixture(unpackedLength: 8) { downloader, _ in
            let directory = try makeDownloadDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appendingPathComponent("output")
            let original = Data("previous download".utf8)
            try original.write(to: destination)

            let error = await #expect(throws: XetDownloaderError.self) {
                try await downloader.download(Self.fileID, to: destination)
            }
            #expect(error?.code == .invalidReconstruction)
            #expect(try Data(contentsOf: destination) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["output"])
        }
    }

    @Test func rangeBeyondEndReportsActualOutputSize() async throws {
        try await withFixture { downloader, _ in
            let progress = ProgressRecorder()
            let data = try await downloader.data(
                for: Self.fileID,
                byteRange: 0 ..< UInt64.max,
                progress: progress.record
            )
            #expect(data.count == 12)
            #expect(progress.values.last == .init(completed: 12, total: 12))
        }
    }

    @Test func failureAndRetryHaveIndependentCounts() async throws {
        try await withFixture(failingBAttempts: 1, bFailureStatus: .forbidden) { downloader, _ in
            let failedProgress = ProgressRecorder()
            await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID, progress: failedProgress.record)
            }
            #expect(failedProgress.values == [.init(completed: 4, total: 12)])

            let retryProgress = ProgressRecorder()
            let data = try await downloader.data(for: Self.fileID, progress: retryProgress.record)
            #expect(data.count == 12)
            #expect(retryProgress.values.first == .init(completed: 4, total: 12))
            #expect(retryProgress.values.last == .init(completed: 12, total: 12))
            #expect(failedProgress.values.count == 1)
        }
    }

    @Test func cancellationDoesNotComplete() async throws {
        try await withFixture { downloader, _ in
            let progress = ProgressRecorder()
            let task = Task {
                try await downloader.data(for: Self.fileID) { completed, total in
                    progress.record(completed, total)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(progress.values == [.init(completed: 4, total: 12)])
        }
    }

    @Test func slowTransferReportsMoreThanOneIntermediateUpdate() async throws {
        try await withFixture(delayB: .milliseconds(250)) { downloader, _ in
            let progress = ProgressRecorder()
            _ = try await downloader.data(for: Self.fileID, progress: progress.record)
            #expect(
                progress.values == [
                    .init(completed: 4, total: 12),
                    .init(completed: 8, total: 12),
                    .init(completed: 12, total: 12),
                ]
            )
        }
    }

    @Test func largeSingleTermInMemoryReportsOnlyCompletion() async throws {
        let xorb = StreamedXorbFixture()
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb
        ) { downloader, requests in
            let progress = ProgressRecorder()
            let output = try await downloader.data(for: Self.fileID) { completed, total in
                // Decoded chunks do not count until the complete term is written.
                #expect(requests.sentChunks == xorb.chunks.count)
                progress.record(completed, total)
            }

            #expect(output == xorb.output)
            #expect(requests.count(for: "/a") == 1)
            #expect(requests.sentChunks == 128)
            let expectedBytes: Int64 = 8 * 1024 * 1024
            #expect(progress.values == [.init(completed: expectedBytes, total: expectedBytes)])
        }
    }

    @Test func largeSingleTermOnDiskReportsChunksAsTheyArrive() async throws {
        let xorb = StreamedXorbFixture()
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb
        ) { downloader, requests in
            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: destination) }
            let progress = ProgressRecorder()
            let chunksSentAtFirstUpdate = Counter()
            let written = try await downloader.download(Self.fileID, to: destination) { completed, total in
                if progress.values.isEmpty {
                    chunksSentAtFirstUpdate.value = requests.sentChunks
                }
                progress.record(completed, total)
            }

            #expect(written == Int64(xorb.output.count))
            #expect(try Data(contentsOf: destination) == xorb.output)
            #expect(requests.count(for: "/a") == 1)
            // The first update arrives while the term is still downloading.
            #expect(chunksSentAtFirstUpdate.value < xorb.chunks.count)
            #expect(progress.values.first?.completed ?? 0 > 0)
            // The response spans more than six throttle intervals.
            #expect(progress.values.count > 3)
            #expect(progress.values.map(\.completed) == progress.values.map(\.completed).sorted())
            #expect(progress.values.allSatisfy { $0.total == Int64(xorb.output.count) })
            #expect(progress.values.filter { $0.completed == $0.total }.count == 1)
            #expect(progress.values.last?.completed == Int64(xorb.output.count))
        }
    }

    @Test(arguments: [false, true])
    func termsCoveringPartsOfOneFetchWriteInTermOrder(writeToDisk: Bool) async throws {
        let xorb = StreamedXorbFixture()
        // Two terms share one fetch and appear in the file in reverse chunk order.
        let termRanges = [64 ..< 128, 0 ..< 64]
        try await withFixture(streamedXorb: xorb, termRanges: termRanges) { downloader, requests in
            let output: Data
            if writeToDisk {
                let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: destination) }
                let written = try await downloader.download(Self.fileID, to: destination)
                #expect(written == Int64(xorb.output.count))
                output = try Data(contentsOf: destination)
            } else {
                output = try await downloader.data(for: Self.fileID)
            }

            let half = xorb.output.count / 2
            #expect(output == xorb.output[half...] + xorb.output[..<half])
            #expect(requests.count(for: "/a") == 1)
        }
    }

    @Test(arguments: [false, true])
    func cancellationWhileWaitingForFetchDoesNotComplete(writeToDisk: Bool) async throws {
        try await withFixture(delayB: .seconds(2)) { downloader, requests in
            let directory = try makeDownloadDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appendingPathComponent("output")
            let original = Data("previous download".utf8)
            try original.write(to: destination)
            let progress = ProgressRecorder()
            let task = Task {
                if writeToDisk {
                    try await downloader.download(Self.fileID, to: destination, progress: progress.record)
                } else {
                    _ = try await downloader.data(for: Self.fileID, progress: progress.record)
                }
            }
            defer { task.cancel() }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while requests.count(for: "/b") == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(requests.count(for: "/b") == 1)
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(progress.values == [.init(completed: 4, total: 12)])
            #expect(try Data(contentsOf: destination) == original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["output"])
        }
    }

    @Test(arguments: [false, true])
    func diskFailureDoesNotComplete(existingFile: Bool) async throws {
        try await withFixture(failingBAttempts: 1, bFailureStatus: .forbidden) { downloader, _ in
            let directory = try makeDownloadDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appendingPathComponent("output")
            let original = Data("previous download".utf8)
            if existingFile { try original.write(to: destination) }

            let progress = ProgressRecorder()
            await #expect(throws: XetDownloaderError.self) {
                try await downloader.download(Self.fileID, to: destination, progress: progress.record)
            }
            #expect(progress.values == [.init(completed: 4, total: 12)])
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(files == (existingFile ? ["output"] : []))
            if existingFile {
                #expect(try Data(contentsOf: destination) == original)
            }
        }
    }

    @Test func failedPublicationPreservesDirectory() async throws {
        try await withFixture { downloader, _ in
            let directory = try makeDownloadDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let destination = directory.appendingPathComponent("output")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let progress = ProgressRecorder()
            await #expect(throws: POSIXError.self) {
                try await downloader.download(
                    Self.fileID,
                    byteRange: 0 ..< 0,
                    to: destination,
                    progress: progress.record
                )
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["output"])
            #expect(progress.values.isEmpty)
        }
    }

    @Test func fetchThatKeepsMakingProgressOutlastsTheRetryLimit() async throws {
        // Each attempt receives more chunks before the connection drops,
        // so the fetch takes 4 attempts, more than the fixture's 2 retries allow.
        let xorb = StreamedXorbFixture()
        let directory = try makeDownloadDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("output")
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb,
            dropsStreamedXorbAfterChunks: [40, 80, 120],
            outputDirectory: directory
        ) { downloader, requests in
            try await downloader.download(Self.fileID, to: destination)
            #expect(try Data(contentsOf: destination) == xorb.output)
            #expect(requests.count(for: "/a") == 4)
            // Each retry continued from the first chunk the previous attempt didn't deliver.
            #expect(requests.sentChunks == xorb.chunks.count)
        }
    }

    @Test(arguments: [false, true])
    func retryAfterDroppedStreamFetchesOnlyUndeliveredChunks(writeToDisk: Bool) async throws {
        let xorb = StreamedXorbFixture()
        let directory = try makeDownloadDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("output")
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb,
            dropsStreamedXorbAfterChunks: [40],
            outputDirectory: writeToDisk ? directory : nil
        ) { downloader, requests in
            let progress = ProgressRecorder()
            let data: Data
            if writeToDisk {
                try await downloader.download(Self.fileID, to: destination, progress: progress.record)
                data = try Data(contentsOf: destination)
            } else {
                data = try await downloader.data(for: Self.fileID, progress: progress.record)
            }

            #expect(data == xorb.output)
            #expect(requests.count(for: "/a") == 2)
            // Nothing shows which chunks reached memory before the drop,
            // so only a download to disk can tell that none are sent again.
            if writeToDisk {
                #expect(requests.sentChunks == xorb.chunks.count)
            }
            let total = Int64(xorb.output.count)
            #expect(progress.values.allSatisfy { $0.total == total && $0.completed <= total })
            #expect(progress.values.map(\.completed) == progress.values.map(\.completed).sorted())
            #expect(progress.values.last == .init(completed: total, total: total))
            #expect(progress.values.filter { $0.completed == $0.total }.count == 1)
        }
    }

    @Test func fetchContinuesWithARefreshedURLAfterItExpires() async throws {
        // The first attempt drops after 40 chunks, its URL then expires,
        // and the fetch continues with the new URL's signed range.
        let xorb = StreamedXorbFixture()
        let directory = try makeDownloadDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("output")
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb,
            dropsStreamedXorbAfterChunks: [40],
            outputDirectory: directory,
            expiresFetchURLsAfterFirstRequest: true
        ) { downloader, requests in
            try await downloader.download(Self.fileID, to: destination)
            #expect(try Data(contentsOf: destination) == xorb.output)
            #expect(requests.count(for: "/v2/reconstructions/\(Self.fileID)") == 2)
            #expect(requests.count(for: "/a") == 3)
            #expect(requests.sentChunks == xorb.chunks.count)
        }
    }

    @Test func continuedFetchRequiresPartialContent() async throws {
        // The retry asks for the rest of the range, but the server sends the whole xorb.
        let xorb = StreamedXorbFixture()
        let directory = try makeDownloadDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("output")
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb,
            dropsStreamedXorbAfterChunks: [40],
            outputDirectory: directory,
            ignoresRangeOnRetry: true
        ) { downloader, requests in
            let error = await #expect(throws: XetDownloaderError.self) {
                try await downloader.download(Self.fileID, to: destination)
            }
            #expect(error?.code == .fetchFailed)
            #expect(error?.statusCode == 200)
            #expect(requests.count(for: "/a") == 2)
        }
    }

    @Test func retryRangeStartsAfterTheEncodedBytesOfDeliveredChunks() async throws {
        let xorb = StreamedXorbFixture(compressedChunkLengths: [1_000, 5_000, 20_000, 3_000, 9_000, 2_000])
        let directory = try makeDownloadDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("output")
        try await withFixture(
            hashes: ["a"],
            unpackedLength: UInt32(xorb.output.count),
            streamedXorb: xorb,
            dropsStreamedXorbAfterChunks: [3],
            outputDirectory: directory,
            // The retry delivers chunks of both terms.
            termRanges: [0 ..< 4, 4 ..< 6]
        ) { downloader, requests in
            try await downloader.download(Self.fileID, to: destination)
            #expect(try Data(contentsOf: destination) == xorb.output)
            let end = xorb.encodedByteCount - 1
            #expect(requests.xorbRanges == ["bytes=0-\(end)", "bytes=\(xorb.encodedOffsets[3])-\(end)"])
            #expect(requests.sentChunks == xorb.chunks.count)
        }
    }

    @Test func concurrentDownloadsKeepSeparateCounts() async throws {
        try await withFixture { downloader, _ in
            let full = ProgressRecorder()
            let partial = ProgressRecorder()
            async let data = downloader.data(for: Self.fileID, progress: full.record)
            async let range = downloader.data(for: Self.fileID, byteRange: 0 ..< 6, progress: partial.record)
            let (fullData, partialData) = try await (data, range)
            #expect(fullData.count == 12)
            #expect(partialData.count == 6)
            #expect(full.values.allSatisfy { $0.total == 12 })
            #expect(partial.values.allSatisfy { $0.total == 6 })
            #expect(full.values.last?.completed == 12)
            #expect(partial.values.last?.completed == 6)
        }
    }

    @Test(arguments: [false, true])
    func refusedFetchIsMadeAgainWithAFreshURL(writeToDisk: Bool) async throws {
        try await withFixture(refusedFetchURLReconstructions: 1) { downloader, requests in
            let data: Data
            if writeToDisk {
                let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: destination) }
                try await downloader.download(Self.fileID, to: destination)
                data = try Data(contentsOf: destination)
            } else {
                data = try await downloader.data(for: Self.fileID)
            }

            #expect(data == Data("aaaaBBBBaaaa".utf8))
            #expect(requests.count(for: "/v2/reconstructions/\(Self.fileID)") == 2)
            #expect(requests.count(for: "/a") == 2)
            // The fetch of "b" starts with the fresh URL.
            #expect(requests.count(for: "/b") == 1)
        }
    }

    @Test(arguments: [0, 500])
    func refusedFetchesShareOneNewReconstruction(delayBMilliseconds: Int64) async throws {
        // Without a delay, "b" is refused while the new reconstruction is on its way.
        // With one, "b" is refused after it has arrived.
        try await withFixture(
            delayB: .milliseconds(delayBMilliseconds),
            refusedFetchURLReconstructions: 1,
            refreshedReconstructionDelay: .milliseconds(100),
            maxConcurrentFetches: 2
        ) { downloader, requests in
            let data = try await downloader.data(for: Self.fileID)
            #expect(data == Data("aaaaBBBBaaaa".utf8))
            #expect(requests.count(for: "/v2/reconstructions/\(Self.fileID)") == 2)
            #expect(requests.count(for: "/a") == 2)
            #expect(requests.count(for: "/b") == 2)
        }
    }

    @Test func failedURLRefreshIsRetriedWithTheFetch() async throws {
        // The refresh's reconstruction request fails on its first attempt and the fixture's 2 retries,
        // so the fetch is retried, and its refresh succeeds.
        try await withFixture(refusedFetchURLReconstructions: 1, failingRefreshAttempts: 3) {
            downloader,
            requests in
            let data = try await downloader.data(for: Self.fileID)
            #expect(data == Data("aaaaBBBBaaaa".utf8))
            #expect(requests.count(for: "/v2/reconstructions/\(Self.fileID)") == 5)
            #expect(requests.count(for: "/a") == 3)
        }
    }

    @Test func cancellationDuringURLRefreshIsPrompt() async throws {
        try await withFixture(refusedFetchURLReconstructions: 1, refreshedReconstructionDelay: .seconds(3)) {
            downloader,
            requests in
            let task = Task { try await downloader.data(for: Self.fileID) }
            // Wait until the refused fetch has asked for the new reconstruction.
            while requests.count(for: "/v2/reconstructions/\(Self.fileID)") < 2 {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let start = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(ContinuousClock.now - start < .seconds(1))
        }
    }

    @Test func refusedFreshURLFailsTheFetch() async throws {
        try await withFixture(refusedFetchURLReconstructions: 2) { downloader, requests in
            let error = await #expect(throws: XetDownloaderError.self) {
                _ = try await downloader.data(for: Self.fileID)
            }
            #expect(error?.code == .fetchFailed)
            #expect(error?.statusCode == 403)
            #expect(requests.count(for: "/v2/reconstructions/\(Self.fileID)") == 2)
            #expect(requests.count(for: "/a") == 2)
        }
    }

    @Test func fastCachedTermsLimitCallbackFrequency() async throws {
        try await withFixture(hashes: Array(repeating: "a", count: 500)) { downloader, requests in
            let progress = ProgressRecorder()
            let data = try await downloader.data(for: Self.fileID, progress: progress.record)
            #expect(data.count == 2000)
            #expect(requests.count(for: "/a") == 1)
            #expect(
                progress.values == [
                    .init(completed: 4, total: 2000),
                    .init(completed: 2000, total: 2000),
                ]
            )
        }
    }
}

private func makeDownloadDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private final class ProgressRecorder: @unchecked Sendable {
    struct Value: Equatable {
        let completed: Int64
        let total: Int64
    }

    private let lock = NSLock()
    private var storage: [Value] = []

    var values: [Value] { lock.withLock { storage } }

    func record(_ completed: Int64, _ total: Int64) {
        lock.withLock {
            storage.append(Value(completed: completed, total: total))
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String: Int] = [:]
    private var responses: [String: Int] = [:]
    private var chunkCount = 0
    private var ranges: [String] = []

    var total: Int { lock.withLock { paths.values.reduce(0, +) } }
    var sentChunks: Int { lock.withLock { chunkCount } }

    /// The `Range` header of each request for the streamed xorb, in order.
    var xorbRanges: [String] { lock.withLock { ranges } }

    func recordXorbRange(_ range: String) {
        lock.withLock { ranges.append(range) }
    }

    func count(for path: String) -> Int { lock.withLock { paths[path, default: 0] } }
    func responseCount(for path: String) -> Int { lock.withLock { responses[path, default: 0] } }

    func recordChunk() {
        lock.withLock { chunkCount += 1 }
    }

    func record(_ path: String) -> Int {
        lock.withLock {
            paths[path, default: 0] += 1
            return paths[path, default: 0]
        }
    }

    func recordResponse(_ path: String) {
        lock.withLock { responses[path, default: 0] += 1 }
    }
}

/// An 8 MiB term containing 128 distinct, uncompressed 64 KiB chunks.
private struct StreamedXorbFixture: Sendable {
    let chunks: [Data]
    let decodedLengths: [Int]
    let output: Data

    var encodedByteCount: Int { encodedOffsets.last! }

    /// The offset of each chunk in the encoded range, followed by the range's length.
    var encodedOffsets: [Int] { chunks.reduce(into: [0]) { $0.append($0.last! + $1.count) } }

    init() {
        var chunks: [Data] = []
        var output = Data()
        for index in 0 ..< 128 {
            let payload = Data(repeating: UInt8(index), count: 64 * 1024)
            // Both 24-bit length fields contain 65536, in little-endian order.
            chunks.append(Data([0, 0, 0, 1, 0, 0, 0, 1]) + payload)
            output.append(payload)
        }
        self.chunks = chunks
        self.decodedLengths = Array(repeating: 64 * 1024, count: chunks.count)
        self.output = output
    }

    /// LZ4 chunks of one repeated byte with the given decoded lengths, of at least 20 bytes.
    ///
    /// Each block is a literal and a match that repeats it,
    /// so its encoded length differs from its decoded length.
    init(compressedChunkLengths lengths: [Int]) {
        var chunks: [Data] = []
        var output = Data()
        for (index, length) in lengths.enumerated() {
            let byte = UInt8(index + 1)
            let extraMatchLength = length - 20
            var block = Data([0x1F, byte, 1, 0])
            block.append(Data(repeating: 255, count: extraMatchLength / 255))
            block.append(UInt8(extraMatchLength % 255))
            let header = [
                0, UInt8(block.count & 0xFF), UInt8(block.count >> 8), 0,
                1, UInt8(length & 0xFF), UInt8(length >> 8 & 0xFF), UInt8(length >> 16),
            ]
            chunks.append(Data(header) + block)
            output.append(Data(repeating: byte, count: length))
        }
        self.chunks = chunks
        self.decodedLengths = lengths
        self.output = output
    }
}

/// A fixture host that refuses connections.
private enum UnreachableHost {
    /// The token response points to a CAS server that isn't running.
    case cas

    /// The reconstruction points to xorb URLs on a host that isn't running.
    case xorbs
}

/// A closed loopback port, used for hosts that refuse connections.
private let closedPortBase = "http://127.0.0.1:1"

/// A way to make the fixture's xorb responses invalid.
private enum XorbCorruption {
    /// The chunk header has an unsupported version.
    case header

    /// The chunk header is valid, but its LZ4 payload can't be decompressed.
    case lz4Payload
}

/// Serves token, reconstruction, and uncompressed xorb responses over loopback.
private final class FixtureHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let hashes: [String]
    private let offset: UInt64
    private let unpackedLength: UInt32
    private let failingTokenAttempts: Int
    private let failingReconstructionAttempts: Int
    private let failingBAttempts: Int
    private let bFailureStatus: HTTPResponseStatus
    private let corruption: XorbCorruption?
    private let unreachable: UnreachableHost?
    private let dropsXorbConnection: Bool
    private let delayB: TimeAmount
    private let streamedXorb: StreamedXorbFixture?
    private let dropsStreamedXorbAfterChunks: [Int]
    private let outputDirectory: URL?
    private let ignoresRangeOnRetry: Bool
    private let expiresFetchURLsAfterFirstRequest: Bool
    private let termRanges: [Range<Int>]?
    private let refusedFetchURLReconstructions: Int
    private let failingRefreshAttempts: Int
    private let refreshedReconstructionDelay: TimeAmount
    private let requests: RequestRecorder

    init(
        hashes: [String],
        offset: UInt64,
        unpackedLength: UInt32,
        failingTokenAttempts: Int,
        failingReconstructionAttempts: Int,
        failingBAttempts: Int,
        bFailureStatus: HTTPResponseStatus,
        corruption: XorbCorruption?,
        unreachable: UnreachableHost?,
        dropsXorbConnection: Bool,
        delayB: TimeAmount,
        streamedXorb: StreamedXorbFixture?,
        dropsStreamedXorbAfterChunks: [Int],
        outputDirectory: URL?,
        ignoresRangeOnRetry: Bool,
        expiresFetchURLsAfterFirstRequest: Bool,
        termRanges: [Range<Int>]?,
        refusedFetchURLReconstructions: Int,
        failingRefreshAttempts: Int,
        refreshedReconstructionDelay: TimeAmount,
        requests: RequestRecorder
    ) {
        self.hashes = hashes
        self.offset = offset
        self.unpackedLength = unpackedLength
        self.failingTokenAttempts = failingTokenAttempts
        self.failingReconstructionAttempts = failingReconstructionAttempts
        self.failingBAttempts = failingBAttempts
        self.bFailureStatus = bFailureStatus
        self.corruption = corruption
        self.unreachable = unreachable
        self.dropsXorbConnection = dropsXorbConnection
        self.delayB = delayB
        self.streamedXorb = streamedXorb
        self.dropsStreamedXorbAfterChunks = dropsStreamedXorbAfterChunks
        self.outputDirectory = outputDirectory
        self.ignoresRangeOnRetry = ignoresRangeOnRetry
        self.expiresFetchURLsAfterFirstRequest = expiresFetchURLsAfterFirstRequest
        self.termRanges = termRanges
        self.refusedFetchURLReconstructions = refusedFetchURLReconstructions
        self.failingRefreshAttempts = failingRefreshAttempts
        self.refreshedReconstructionDelay = refreshedReconstructionDelay
        self.requests = requests
    }

    /// Terms for the reconstruction response.
    ///
    /// `termRanges` describes terms that cover parts of the streamed xorb;
    /// otherwise every term covers the whole fetch range.
    private var terms: [CASClient.ReconstructionResponse.Term] {
        if let termRanges, let streamedXorb {
            return termRanges.map {
                let length = streamedXorb.decodedLengths[$0].reduce(0, +)
                return .init(hash: "a", unpackedLength: UInt32(length), range: $0)
            }
        }
        let chunkRange = 0 ..< (streamedXorb?.chunks.count ?? 1)
        return hashes.map { .init(hash: $0, unpackedLength: unpackedLength, range: chunkRange) }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let request) = unwrapInboundIn(data) else { return }
        let path = String(request.uri.prefix { $0 != "?" })
        let attempt = requests.record(path)
        if path == "/a", let streamedXorb {
            let signing = signingReconstruction(of: request.uri)
            if expiresFetchURLsAfterFirstRequest, attempt > 1, signing == 1 {
                let head = HTTPResponseHead(
                    version: .http1_1,
                    status: .forbidden,
                    headers: HTTPHeaders([("Content-Length", "0")])
                )
                context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                return
            }
            // A retry asks for the rest of the signed range, starting at a chunk boundary.
            let signed = signedByteRange(forReconstruction: signing ?? 1)
            let range = request.headers.first(name: "Range") ?? ""
            requests.recordXorbRange(range)
            let requestedStart = Int(range.dropFirst("bytes=".count).prefix { $0 != "-" }) ?? -1
            let start = requestedStart - Int(signed.lowerBound)
            #expect(range.hasSuffix("-\(signed.upperBound)"))
            guard let firstChunk = streamedXorb.encodedOffsets.firstIndex(of: start) else {
                Issue.record("Range \(range) doesn't start at a chunk")
                context.close(promise: nil)
                return
            }
            let ignoresRange = ignoresRangeOnRetry && attempt > 1
            send(
                streamedXorb,
                from: ignoresRange ? 0 : firstChunk,
                signedRange: signed,
                status: ignoresRange ? .ok : .partialContent,
                context: context,
                dropAfter: dropsStreamedXorbAfterChunks.dropFirst(attempt - 1).first
            )
            return
        }
        let base = "http://127.0.0.1:\(context.channel.localAddress!.port!)"
        var status = HTTPResponseStatus.ok
        var contentRange: String?
        let body: Data
        if path == "/token", attempt <= failingTokenAttempts {
            status = .tooManyRequests
            body = Data()
        } else if path.hasPrefix("/v2/reconstructions/"),
            attempt <= failingReconstructionAttempts || (2 ..< failingRefreshAttempts + 2).contains(attempt)
        {
            status = .serviceUnavailable
            body = Data()
        } else if path == "/token" {
            let casBase = unreachable == .cas ? closedPortBase : base
            body = Data(
                """
                {"accessToken":"fixture","exp":4102444800,"casUrl":"\(casBase)"}
                """.utf8
            )
        } else if path.hasPrefix("/v2/reconstructions/") {
            let chunkRange = 0 ..< (streamedXorb?.chunks.count ?? 1)
            let byteRange = signedByteRange(forReconstruction: attempt)
            let terms = self.terms
            let xorbBase = unreachable == .xorbs ? closedPortBase : base
            let signature = fetchURLSignature(forReconstruction: attempt)
            let reconstruction = CASClient.ReconstructionResponseV2(
                offsetIntoFirstRange: offset,
                terms: terms,
                xorbs: Dictionary(
                    uniqueKeysWithValues: Set(terms.map(\.hash)).map {
                        let fetch = CASClient.ReconstructionResponseV2.XorbFetch(
                            url: "\(xorbBase)/\($0)\(signature)",
                            ranges: [.init(chunks: chunkRange, bytes: byteRange)]
                        )
                        return ($0, [fetch])
                    }
                )
            )
            body = try! JSONEncoder().encode(reconstruction)
        } else if let reconstruction = signingReconstruction(of: request.uri),
            reconstruction <= refusedFetchURLReconstructions
                || request.headers.first(name: "Range") != httpRange(signedByReconstruction: reconstruction)
        {
            status = .forbidden
            body = Data()
        } else if path == "/b", attempt <= failingBAttempts {
            status = bFailureStatus
            body = Data()
        } else if path == "/a" || path == "/b" {
            switch corruption {
            case .header:
                // A version byte other than 0 makes the chunk header invalid.
                body = Data([9, 4, 0, 0, 0, 4, 0, 0]) + Data("aaaa".utf8)
            case .lz4Payload:
                // A valid LZ4 chunk header followed by a match whose offset
                // points before the start of the output.
                body = Data([0, 4, 0, 0, 1, 4, 0, 0]) + Data([0x10, 0x61, 0x05, 0x00])
            case nil:
                body = Data([0, 4, 0, 0, 0, 4, 0, 0]) + Data((path == "/a" ? "aaaa" : "BBBB").utf8)
            }
            // A refreshed URL signs a range that starts after byte 0.
            // Honor that Range with 206; a 200 body would be the whole object.
            if let range = request.headers.first(name: "Range") {
                let bounds = range.dropFirst("bytes=".count).split(separator: "-")
                if bounds.count == 2, let start = Int(bounds[0]), start > 0, let end = Int(bounds[1]) {
                    status = .partialContent
                    contentRange = "bytes \(start)-\(end)/*"
                }
            }
        } else {
            status = .notFound
            body = Data()
        }
        var headers = HTTPHeaders([("Content-Length", "\(body.count)")])
        if let contentRange {
            headers.add(name: "Content-Range", value: contentRange)
        }
        let head = HTTPResponseHead(
            version: .http1_1,
            status: status,
            headers: headers
        )
        let response = NIOLoopBound((context, head, body), eventLoop: context.eventLoop)
        let requests = self.requests
        let dropsConnection = dropsXorbConnection && (path == "/a" || path == "/b")
        var delay = path == "/b" ? delayB : .nanoseconds(0)
        if path.hasPrefix("/v2/reconstructions/"), attempt > 1 {
            delay = refreshedReconstructionDelay
        }
        context.eventLoop.scheduleTask(in: delay) {
            let (context, head, body) = response.value
            requests.recordResponse(path)
            if dropsConnection {
                // Send the head and part of the body, then close the connection.
                context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
                context.writeAndFlush(
                    NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: body.prefix(4))))),
                    promise: nil
                )
                context.close(promise: nil)
                return
            }
            context.write(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: body)))), promise: nil)
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
        }
    }

    /// The query that signs the fetch URLs of a reconstruction,
    /// or nothing if no fetch URLs are refused.
    private func fetchURLSignature(forReconstruction attempt: Int) -> String {
        signsFetchURLs ? "?reconstruction=\(attempt)" : ""
    }

    /// Whether fetch URLs carry the reconstruction that signed them.
    private var signsFetchURLs: Bool {
        refusedFetchURLReconstructions > 0 || expiresFetchURLsAfterFirstRequest
    }

    /// The byte range a reconstruction signs its fetch URLs for.
    ///
    /// A presigned URL is refused for bytes outside its signed range.
    /// When fetch URLs are refused, each new reconstruction moves the range,
    /// so a fetch that keeps a stale `Range` header is refused too.
    private func signedByteRange(forReconstruction attempt: Int) -> ClosedRange<UInt64> {
        let start = signsFetchURLs ? UInt64(attempt - 1) * 100 : 0
        return start ... start + UInt64((streamedXorb?.encodedByteCount ?? 12) - 1)
    }

    private func httpRange(signedByReconstruction attempt: Int) -> String {
        let range = signedByteRange(forReconstruction: attempt)
        return "bytes=\(range.lowerBound)-\(range.upperBound)"
    }

    /// The reconstruction that signed a fetch URL.
    private func signingReconstruction(of uri: String) -> Int? {
        URLComponents(string: uri)?.queryItems?.first { $0.name == "reconstruction" }?.value.flatMap { Int($0) }
    }

    /// Streams the xorb one chunk at a time, starting at chunk `first`.
    ///
    /// If `dropAfter` is set, closes the connection before sending the chunk at that index.
    private func send(
        _ xorb: StreamedXorbFixture,
        from first: Int,
        signedRange: ClosedRange<UInt64>,
        status: HTTPResponseStatus = .partialContent,
        context: ChannelHandlerContext,
        dropAfter: Int? = nil
    ) {
        let start = xorb.chunks[..<first].reduce(0) { $0 + $1.count }
        let firstByte = signedRange.lowerBound + UInt64(start)
        let head = HTTPResponseHead(
            version: .http1_1,
            status: status,
            headers: HTTPHeaders([
                ("Content-Length", "\(xorb.encodedByteCount - start)"),
                ("Content-Range", "bytes \(firstByte)-\(signedRange.upperBound)/*"),
            ])
        )
        context.writeAndFlush(NIOAny(HTTPServerResponsePart.head(head)), promise: nil)
        let boundContext = NIOLoopBound(context, eventLoop: context.eventLoop)
        let requests = self.requests
        let outputDirectory = self.outputDirectory
        let dropped = NIOLoopBoundBox(false, eventLoop: context.eventLoop)
        for (index, chunk) in xorb.chunks.enumerated().dropFirst(first) {
            // Spread the response over more than six progress reporting intervals.
            context.eventLoop.scheduleTask(in: .milliseconds(Int64(index - first) * 5)) {
                let context = boundContext.value
                guard context.channel.isActive, !dropped.value else { return }
                if index == dropAfter {
                    dropped.value = true
                    let written = xorb.decodedLengths[..<index].reduce(0, +)
                    closeConnection(boundContext, onceOutputIn: outputDirectory, holds: written)
                    return
                }
                requests.recordChunk()
                context.writeAndFlush(
                    NIOAny(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: chunk)))),
                    promise: nil
                )
                if index == xorb.chunks.count - 1 {
                    context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil)), promise: nil)
                }
            }
        }
    }
}

/// Closes the connection after the client writes the expected bytes to its staging file.
/// Each disk download has its own directory with a single file in it.
private func closeConnection(
    _ context: NIOLoopBound<ChannelHandlerContext>,
    onceOutputIn directory: URL?,
    holds length: Int
) {
    if let directory {
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey]
        )
        let size = try? files?.first?.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if (size ?? 0) < length, context.value.channel.isActive {
            context.value.eventLoop.scheduleTask(in: .milliseconds(1)) {
                closeConnection(context, onceOutputIn: directory, holds: length)
            }
            return
        }
    }
    context.value.close(promise: nil)
}

private func withFixture(
    hashes: [String] = ["a", "b", "a"],
    offset: UInt64 = 0,
    unpackedLength: UInt32 = 4,
    failingTokenAttempts: Int = 0,
    failingReconstructionAttempts: Int = 0,
    failingBAttempts: Int = 0,
    bFailureStatus: HTTPResponseStatus = .internalServerError,
    corruption: XorbCorruption? = nil,
    unreachable: UnreachableHost? = nil,
    dropsXorbConnection: Bool = false,
    delayB: TimeAmount = .nanoseconds(0),
    streamedXorb: StreamedXorbFixture? = nil,
    dropsStreamedXorbAfterChunks: [Int] = [],
    outputDirectory: URL? = nil,
    ignoresRangeOnRetry: Bool = false,
    expiresFetchURLsAfterFirstRequest: Bool = false,
    termRanges: [Range<Int>]? = nil,
    refusedFetchURLReconstructions: Int = 0,
    failingRefreshAttempts: Int = 0,
    refreshedReconstructionDelay: TimeAmount = .nanoseconds(0),
    maxConcurrentFetches: Int = 1,
    _ body: (XetDownloader, RequestRecorder) async throws -> Void
) async throws {
    let requests = RequestRecorder()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    let channel = try await ServerBootstrap(group: group)
        .childChannelInitializer { channel in
            channel.pipeline.configureHTTPServerPipeline().flatMap {
                channel.pipeline.addHandler(
                    FixtureHandler(
                        hashes: hashes,
                        offset: offset,
                        unpackedLength: unpackedLength,
                        failingTokenAttempts: failingTokenAttempts,
                        failingReconstructionAttempts: failingReconstructionAttempts,
                        failingBAttempts: failingBAttempts,
                        bFailureStatus: bFailureStatus,
                        corruption: corruption,
                        unreachable: unreachable,
                        dropsXorbConnection: dropsXorbConnection,
                        delayB: delayB,
                        streamedXorb: streamedXorb,
                        dropsStreamedXorbAfterChunks: dropsStreamedXorbAfterChunks,
                        outputDirectory: outputDirectory,
                        ignoresRangeOnRetry: ignoresRangeOnRetry,
                        expiresFetchURLsAfterFirstRequest: expiresFetchURLsAfterFirstRequest,
                        termRanges: termRanges,
                        refusedFetchURLReconstructions: refusedFetchURLReconstructions,
                        failingRefreshAttempts: failingRefreshAttempts,
                        refreshedReconstructionDelay: refreshedReconstructionDelay,
                        requests: requests
                    )
                )
            }
        }
        .bind(host: "127.0.0.1", port: 0).get()
    var configuration = XetDownloader.Configuration.default
    configuration.allowsInsecureConnections = true
    configuration.poolSize = 1
    configuration.prewarmedConnections = 0
    configuration.maxConcurrentFetches = maxConcurrentFetches
    if unreachable != nil {
        // Fail refused connections right away instead of waiting for connectivity.
        configuration.waitsForConnectivity = false
        configuration.connectTimeout = 1
    }
    configuration.scalesFetchConcurrencyAutomatically = false
    configuration.maxRetries = 2
    configuration.retryBaseDelay = 0.01
    let url = URL(string: "http://127.0.0.1:\(channel.localAddress!.port!)/token")!
    do {
        try await Xet.withDownloader(refreshURL: url, configuration: configuration) { downloader in
            try await body(downloader, requests)
        }
        try await channel.close()
        try await group.shutdownGracefully()
    } catch {
        try? await channel.close()
        try? await group.shutdownGracefully()
        throw error
    }
}
