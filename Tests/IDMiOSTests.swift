import XCTest
@testable import IDMiOS

final class IDMiOSTests: XCTestCase {
    func testChunkSplittingFor32Threads() {
        let downloader = MultiThreadDownloader()
        let total: Int64 = 100_000_000
        let chunks = downloader.makeChunks(totalBytes: total, threadCount: 32, supportsRange: true)
        XCTAssertEqual(chunks.count, 32)
        XCTAssertEqual(chunks.first?.startByte, 0)
        XCTAssertEqual(chunks.last?.endByte, total - 1)

        let totalCovered = chunks.reduce(Int64(0)) { $0 + $1.totalBytes }
        XCTAssertEqual(totalCovered, total)
    }

    func testChunkFallbackWhenRangeNotSupported() {
        let downloader = MultiThreadDownloader()
        let chunks = downloader.makeChunks(totalBytes: 10_000_000, threadCount: 32, supportsRange: false)
        XCTAssertEqual(chunks.count, 1)
    }

    func testRFC5987ContentDispositionFilename() {
        let downloader = MultiThreadDownloader()
        let url = URL(string: "https://cdn.example.com/dl?id=999")!
        let resolved = downloader.resolveFilename(
            contentDisposition: "attachment; filename=\"fallback.bin\"; filename*=UTF-8''My%205G%20Movie%202026.mp4",
            suggestedFilename: "dl",
            finalURL: url,
            mimeType: "video/mp4"
        )
        XCTAssertEqual(resolved, "My 5G Movie 2026.mp4")
    }

    func testRedirectedURLAndMimeExtensionFilename() {
        let downloader = MultiThreadDownloader()
        let redirected = URL(string: "https://storage.example.com/files/Ubuntu_24_04_ISO")!
        let resolved = downloader.resolveFilename(
            contentDisposition: nil,
            suggestedFilename: nil,
            finalURL: redirected,
            mimeType: "application/zip"
        )
        XCTAssertEqual(resolved, "Ubuntu_24_04_ISO.zip")
    }

    func testCookieHeaderMatching() {
        let cookie1 = HTTPCookie(properties: [
            .domain: ".example.com",
            .path: "/",
            .name: "session",
            .value: "abc123",
            .secure: "TRUE"
        ])!
        let cookie2 = HTTPCookie(properties: [
            .domain: "other.com",
            .path: "/",
            .name: "other",
            .value: "xyz"
        ])!

        let httpsURL = URL(string: "https://dl.example.com/files/video.mp4")!
        let header = CookieFormatter.header(for: [cookie1, cookie2], matching: httpsURL)
        XCTAssertEqual(header, "session=abc123")

        let httpURL = URL(string: "http://dl.example.com/files/video.mp4")!
        let insecureHeader = CookieFormatter.header(for: [cookie1], matching: httpURL)
        XCTAssertNil(insecureHeader)
    }

    func testHLSMasterPlaylistParsing() {
        let hls = HLSDownloader()
        let m3u8 = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080
        high/index.m3u8
        """
        let base = URL(string: "https://cdn.example.com/video/master.m3u8")!
        let variants = hls.parseMasterPlaylist(m3u8, baseURL: base)
        XCTAssertEqual(variants.count, 2)
        XCTAssertEqual(variants.first?.resolution, "1920x1080")
        XCTAssertEqual(variants.first?.url.absoluteString, "https://cdn.example.com/video/high/index.m3u8")
    }

    func testAtomicResumableMergeAndCleanup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("idm_merge_test_\(UUID().uuidString)", isDirectory: true)
        let tempDir = root.appendingPathComponent("temp", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let part0 = Data(repeating: 0x41, count: 1024)
        let part1 = Data(repeating: 0x42, count: 1024)
        let part2 = Data(repeating: 0x43, count: 512)
        try part0.write(to: tempDir.appendingPathComponent("chunk_0.part"))
        try part1.write(to: tempDir.appendingPathComponent("chunk_1.part"))
        try part2.write(to: tempDir.appendingPathComponent("chunk_2.part"))

        let chunks = [
            ChunkProgress(id: 0, startByte: 0, endByte: 1023, downloadedBytes: 1024, isCompleted: true),
            ChunkProgress(id: 1, startByte: 1024, endByte: 2047, downloadedBytes: 1024, isCompleted: true),
            ChunkProgress(id: 2, startByte: 2048, endByte: 2559, downloadedBytes: 512, isCompleted: true)
        ]

        let downloader = MultiThreadDownloader()
        let outputURL = try await downloader.finalizeMerge(
            chunks: chunks,
            totalBytes: 2560,
            preferredFilename: "movie.mkv",
            tempDirectory: tempDir,
            destinationDirectory: destDir,
            onMerging: { _ in }
        )

        XCTAssertEqual(outputURL.lastPathComponent, "movie.mkv")
        let mergedData = try Data(contentsOf: outputURL)
        XCTAssertEqual(mergedData, part0 + part1 + part2)
        XCTAssertFalse(fm.fileExists(atPath: tempDir.path))
    }

    func testResumingInterruptedMergeDoesNotDuplicateBytes() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("idm_resume_merge_\(UUID().uuidString)", isDirectory: true)
        let tempDir = root.appendingPathComponent("temp", isDirectory: true)
        let destDir = root.appendingPathComponent("dest", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let part0 = Data(repeating: 0x11, count: 1000)
        let part1 = Data(repeating: 0x22, count: 1000)
        let part2 = Data(repeating: 0x33, count: 1000)

        let partialMerged = part0 + Data(repeating: 0xFF, count: 400)
        try partialMerged.write(to: tempDir.appendingPathComponent(".merging.tmp"))
        try Data("1".utf8).write(to: tempDir.appendingPathComponent(".merge_next_index"))
        try part1.write(to: tempDir.appendingPathComponent("chunk_1.part"))
        try part2.write(to: tempDir.appendingPathComponent("chunk_2.part"))

        let chunks = [
            ChunkProgress(id: 0, startByte: 0, endByte: 999, downloadedBytes: 1000, isCompleted: true),
            ChunkProgress(id: 1, startByte: 1000, endByte: 1999, downloadedBytes: 1000, isCompleted: true),
            ChunkProgress(id: 2, startByte: 2000, endByte: 2999, downloadedBytes: 1000, isCompleted: true)
        ]

        let downloader = MultiThreadDownloader()
        XCTAssertTrue(downloader.hasPendingMerge(in: tempDir))
        XCTAssertEqual(downloader.downloadedBytesOnDisk(for: chunks, in: tempDir), 3000)

        let outputURL = try await downloader.finalizeMerge(
            chunks: chunks,
            totalBytes: 3000,
            preferredFilename: "resumed.mkv",
            tempDirectory: tempDir,
            destinationDirectory: destDir,
            onMerging: { _ in }
        )

        let mergedData = try Data(contentsOf: outputURL)
        XCTAssertEqual(mergedData, part0 + part1 + part2)
        let destFiles = try fm.contentsOfDirectory(at: destDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(destFiles.count, 1)
    }

    func testDynamicChunkStealingInclusiveBounds() {
        let initial = [
            ChunkProgress(id: 0, startByte: 0, endByte: 9_999_999, downloadedBytes: 2_000_000, isCompleted: false)
        ]
        let tracker = AtomicProgressTracker(chunks: initial)
        let stolen = tracker.stealHalfOfLargestActiveChunk(minRemainingBytes: 2_097_152, cooldownSeconds: 0)
        XCTAssertNotNil(stolen)

        let all = tracker.snapshot().sorted { $0.startByte < $1.startByte }
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(all[0].startByte, 0)
        XCTAssertEqual(all[0].endByte + 1, all[1].startByte)
        XCTAssertEqual(all[1].endByte, 9_999_999)
        XCTAssertEqual(all[0].totalBytes + all[1].totalBytes, 10_000_000)
    }

    func testStreamingChecksumSHA256AndMD5() async throws {
        let fm = FileManager.default
        let fileURL = fm.temporaryDirectory.appendingPathComponent("checksum_\(UUID().uuidString).txt")
        try Data("hello world".utf8).write(to: fileURL)
        defer { try? fm.removeItem(at: fileURL) }

        let sha = try await ChecksumVerifier.computeHash(for: fileURL, algorithm: .sha256)
        XCTAssertEqual(sha, "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9")
        XCTAssertTrue(ChecksumVerifier.matches(computed: sha, expected: "SHA256: B94D27B9934D3E08A52E52D7DA7DABFAC484EFE37A5380EE9088F7ACE2EFCDE9"))

        let md5 = try await ChecksumVerifier.computeHash(for: fileURL, algorithm: .md5)
        XCTAssertEqual(md5, "5eb63bbbe01eeed093cb22bb8f5acdc3")
    }

    func testFileCategoryClassification() {
        XCTAssertEqual(FileCategory.classify(filename: "Movie.4K.HEVC.mkv"), .videos)
        XCTAssertEqual(FileCategory.classify(filename: "Soundtrack.flac"), .audio)
        XCTAssertEqual(FileCategory.classify(filename: "Ubuntu_24.04.iso"), .archives)
        XCTAssertEqual(FileCategory.classify(filename: "Guide.pdf"), .documents)
        XCTAssertEqual(FileCategory.classify(filename: "random.bin"), .other)
    }

    func testBatchURLParserDeduplicationAndComments() {
        let raw = """
        # Linux ISOs
        https://example.com/a.iso
        https://example.com/b.mp4
        https://example.com/a.iso
        not-a-url
        ftp://ignored.com/file.bin
        """
        let parsed = BatchURLParser.parse(raw)
        XCTAssertEqual(parsed.map(\.absoluteString), [
            "https://example.com/a.iso",
            "https://example.com/b.mp4"
        ])
    }
}
