import XCTest
@testable import IDMiOS

final class IDMiOSTests: XCTestCase {
    func testChunkSplittingForRangeSupportedFile() {
        let downloader = MultiThreadDownloader()
        let chunks = downloader.makeChunks(totalBytes: 10_000_000, threadCount: 8, supportsRange: true)
        XCTAssertEqual(chunks.count, 8)
        XCTAssertEqual(chunks.first?.startByte, 0)
        XCTAssertEqual(chunks.last?.endByte, 9_999_999)

        let totalCovered = chunks.reduce(Int64(0)) { $0 + $1.totalBytes }
        XCTAssertEqual(totalCovered, 10_000_000)
    }

    func testChunkFallbackWhenRangeNotSupported() {
        let downloader = MultiThreadDownloader()
        let chunks = downloader.makeChunks(totalBytes: 10_000_000, threadCount: 8, supportsRange: false)
        XCTAssertEqual(chunks.count, 1)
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
