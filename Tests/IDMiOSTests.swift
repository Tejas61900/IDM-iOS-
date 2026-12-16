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
}
