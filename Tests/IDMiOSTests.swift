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

    func testHLSSplitAudioRenditionMatching() {
        let hls = HLSDownloader()
        let m3u8 = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac-hi",NAME="Spanish",LANGUAGE="es",DEFAULT=NO,AUTOSELECT=YES,URI="audio/es.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac-hi",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=5200000,RESOLUTION=1920x1080,AUDIO="aac-hi"
        video/1080p.m3u8
        """
        let base = URL(string: "https://cdn.example.com/stream/master.m3u8")!
        let variants = hls.parseMasterPlaylist(m3u8, baseURL: base)
        XCTAssertEqual(variants.count, 1)
        XCTAssertEqual(variants.first?.audioGroupID, "aac-hi")
        XCTAssertEqual(variants.first?.audioURL?.absoluteString, "https://cdn.example.com/stream/audio/en.m3u8")
        XCTAssertTrue(variants.first?.label.contains("+ Audio") == true)
    }

    func testArchiveExtractorZipSlipRejection() throws {
        let base = URL(fileURLWithPath: "/tmp/idm_extract_root", isDirectory: true)
        XCTAssertThrowsError(try ArchiveExtractor.safeDestinationURL(entryName: "../evil.txt", inside: base))
        XCTAssertThrowsError(try ArchiveExtractor.safeDestinationURL(entryName: "/etc/passwd", inside: base))
        XCTAssertThrowsError(try ArchiveExtractor.safeDestinationURL(entryName: "sub/../../escape.bin", inside: base))

        let valid = try ArchiveExtractor.safeDestinationURL(entryName: "folder/movie.txt", inside: base)
        XCTAssertTrue(valid.path.hasPrefix(base.standardizedFileURL.path + "/"))
        XCTAssertEqual(valid.lastPathComponent, "movie.txt")
    }

    func testArchiveExtractorRoundTripStoredZip() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("idm_zip_test_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Build a minimal valid Stored ZIP file containing "hello.txt"
        let payload = Data("IDM iOS v1.4.0 ZIP64 Streaming Test!".utf8)
        let nameData = Data("nested/hello.txt".utf8)
        let crc = ArchiveExtractor.crc32(of: payload)
        let size = UInt32(payload.count)

        func u16(_ v: UInt16) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 2) }
        func u32(_ v: UInt32) -> Data { var x = v.littleEndian; return Data(bytes: &x, count: 4) }

        var zip = Data()
        // Local File Header
        zip.append(u32(0x04034b50))
        zip.append(u16(20)) // version
        zip.append(u16(0))  // flags
        zip.append(u16(0))  // method = stored
        zip.append(u16(0))  // mod time
        zip.append(u16(0))  // mod date
        zip.append(u32(crc))
        zip.append(u32(size))
        zip.append(u32(size))
        zip.append(u16(UInt16(nameData.count)))
        zip.append(u16(0))  // extra len
        zip.append(nameData)
        zip.append(payload)

        let cdOffset = UInt32(zip.count)
        // Central Directory Header
        zip.append(u32(0x02014b50))
        zip.append(u16(20)) // version made by
        zip.append(u16(20)) // version needed
        zip.append(u16(0))  // flags
        zip.append(u16(0))  // method = stored
        zip.append(u16(0))  // mod time
        zip.append(u16(0))  // mod date
        zip.append(u32(crc))
        zip.append(u32(size))
        zip.append(u32(size))
        zip.append(u16(UInt16(nameData.count)))
        zip.append(u16(0))  // extra len
        zip.append(u16(0))  // comment len
        zip.append(u16(0))  // disk start
        zip.append(u16(0))  // internal attrs
        zip.append(u32(0))  // external attrs
        zip.append(u32(0))  // local header offset
        zip.append(nameData)

        let cdSize = UInt32(zip.count) - cdOffset
        // End of Central Directory
        zip.append(u32(0x06054b50))
        zip.append(u16(0))  // disk num
        zip.append(u16(0))  // cd disk
        zip.append(u16(1))  // entries on disk
        zip.append(u16(1))  // total entries
        zip.append(u32(cdSize))
        zip.append(u32(cdOffset))
        zip.append(u16(0))  // comment len

        let archiveURL = root.appendingPathComponent("sample.zip")
        try zip.write(to: archiveURL)

        let summary = try ArchiveExtractor.inspect(archiveURL: archiveURL)
        XCTAssertEqual(summary.entryCount, 1)
        XCTAssertEqual(summary.totalUncompressedBytes, Int64(payload.count))

        let extractedDir = try await ArchiveExtractor.extract(archiveURL: archiveURL, to: root)
        let extractedFile = extractedDir.appendingPathComponent("nested/hello.txt")
        let readBack = try Data(contentsOf: extractedFile)
        XCTAssertEqual(readBack, payload)
    }

    func testBackgroundSchedulerNextDateRollsToTomorrowWhenPassed() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 10, minute: 30))!
        let next2AM = BackgroundScheduler.nextScheduledDate(forHour: 2, from: now, calendar: cal)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: next2AM)
        XCTAssertEqual(comps.year, 2026)
        XCTAssertEqual(comps.month, 12)
        XCTAssertEqual(comps.day, 20)
        XCTAssertEqual(comps.hour, 2)
        XCTAssertEqual(comps.minute, 0)
    }

    func testBencodeRoundTripAndRawInfoSlice() throws {
        let infoDict: BencodeValue = .dictionary([
            "length": .integer(4096),
            "name": .bytes(Data("ubuntu.iso".utf8)),
            "piece length": .integer(16384),
            "pieces": .bytes(Data(repeating: 0xAA, count: 20))
        ])
        let root: BencodeValue = .dictionary([
            "announce": .bytes(Data("https://tracker.example.com/announce".utf8)),
            "info": infoDict
        ])
        let encoded = Bencode.encode(root)
        let decoded = try Bencode.decode(encoded)
        XCTAssertEqual(decoded.value, root)
        XCTAssertEqual(decoded.rawInfoBytes, Bencode.encode(infoDict))
    }

    func testMagnetURIHexAndBase32Parsing() throws {
        let hexURI = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Ubuntu+24.04+LTS&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337%2Fannounce"
        let parsedHex = try MagnetLink.parse(hexURI)
        XCTAssertEqual(parsedHex.infoHashHex, "0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(parsedHex.displayName, "Ubuntu 24.04 LTS")
        XCTAssertEqual(parsedHex.trackers.count, 1)

        // Base32 of 20 zero bytes is 32 'A' characters
        let base32URI = "magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&dn=ZeroTest"
        let parsedB32 = try MagnetLink.parse(base32URI)
        XCTAssertEqual(parsedB32.infoHash, Data(repeating: 0, count: 20))
        XCTAssertEqual(parsedB32.displayName, "ZeroTest")
    }

    func testTorrentMetadataMultiFileAndPieceSpans() throws {
        let info: BencodeValue = .dictionary([
            "name": .bytes(Data("Pack".utf8)),
            "piece length": .integer(1000),
            "pieces": .bytes(Data(repeating: 0x11, count: 60)), // 3 pieces
            "files": .list([
                .dictionary(["length": .integer(1500), "path": .list([.bytes(Data("a.bin".utf8))])]),
                .dictionary(["length": .integer(1000), "path": .list([.bytes(Data("sub".utf8)), .bytes(Data("b.bin".utf8))])])
            ])
        ])
        let root: BencodeValue = .dictionary([
            "announce": .bytes(Data("udp://tracker.opentrackr.org:1337/announce".utf8)),
            "info": info
        ])
        let meta = try TorrentMetadata.parse(torrentData: Bencode.encode(root))
        XCTAssertTrue(meta.isMultiFile)
        XCTAssertEqual(meta.totalLength, 2500)
        XCTAssertEqual(meta.pieceCount, 3)
        XCTAssertEqual(meta.pieceSize(at: 2), 500)

        // Piece 1 spans bytes 1000..1999: last 500 bytes of a.bin + first 500 bytes of b.bin
        let spans = meta.fileSpans(forPiece: 1)
        XCTAssertEqual(spans.count, 2)
        XCTAssertEqual(spans[0].relativePath, "Pack/a.bin")
        XCTAssertEqual(spans[0].fileOffset, 1000)
        XCTAssertEqual(spans[0].length, 500)
        XCTAssertEqual(spans[1].relativePath, "Pack/sub/b.bin")
        XCTAssertEqual(spans[1].fileOffset, 0)
        XCTAssertEqual(spans[1].pieceOffset, 500)
        XCTAssertEqual(spans[1].length, 500)

        // Selecting only file 1 (b.bin, bytes 1500..2499) requires pieces 1 and 2, skipping piece 0
        XCTAssertEqual(meta.requiredPieceIndices(selectedFileIDs: [1]), Set([1, 2]))
    }

    func testCompactIPv4AndIPv6PeerParsing() {
        let v4 = Data([192, 168, 1, 10, 0x1A, 0xE1]) // 192.168.1.10:6881
        let parsed4 = TrackerClient.parseCompactIPv4Peers(v4)
        XCTAssertEqual(parsed4, [PeerEndpoint(host: "192.168.1.10", port: 6881)])

        var v6 = Data(repeating: 0, count: 18)
        v6[0] = 0x20; v6[1] = 0x01; v6[15] = 0x01 // 2001:0:0:0:0:0:0:1
        v6[16] = 0x1A; v6[17] = 0xE1 // port 6881
        let parsed6 = TrackerClient.parseCompactIPv6Peers(v6)
        XCTAssertEqual(parsed6, [PeerEndpoint(host: "2001:0:0:0:0:0:0:1", port: 6881)])
    }

    func testSequentialPieceCoordinatorOrder() async {
        let coord = TorrentPieceCoordinator(requiredPieces: Set([2, 4, 5, 7]), sequential: true)
        let peerHas = Set([4, 5, 7])
        let first = await coord.claimNextPiece(availableFromPeer: peerHas)
        let second = await coord.claimNextPiece(availableFromPeer: peerHas)
        XCTAssertEqual(first, 4)
        XCTAssertEqual(second, 5)
    }
}
