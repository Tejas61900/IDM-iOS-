import Foundation
import UniformTypeIdentifiers

enum DownloadEngineError: LocalizedError {
    case linkExpired(statusCode: Int)
    case remoteFileChanged(expected: Int64, actual: Int64)

    var errorDescription: String? {
        switch self {
        case .linkExpired(let code):
            return "Download link expired (HTTP \(code)). Tap Refresh Link to resume without losing progress."
        case .remoteFileChanged(let expected, let actual):
            return "Remote file size changed (\(Formatters.bytes(actual)) vs \(Formatters.bytes(expected)))."
        }
    }
}

struct ProbeResult {
    let totalBytes: Int64
    let supportsRange: Bool
    let suggestedFilename: String?
    let finalURL: URL
}

final class MultiThreadDownloader {
    private let probeSession: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.waitsForConnectivity = true
        self.probeSession = URLSession(configuration: config)
    }

    func probe(url: URL, referer: String?, userAgent: String?, cookieHeader: String? = nil) async throws -> ProbeResult {
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        headReq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        applyHeaders(&headReq, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)

        if let (_, response) = try? await probeSession.data(for: headReq),
           let http = response as? HTTPURLResponse,
           (200...299).contains(http.statusCode) {
            let finalURL = http.url ?? url
            let length = http.expectedContentLength
            let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
            let supportsRange = acceptRanges.contains("bytes") && length > 0
            let filename = resolveFilename(
                contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
                suggestedFilename: response.suggestedFilename,
                finalURL: finalURL,
                mimeType: http.mimeType
            )
            if length > 0 {
                return ProbeResult(totalBytes: length, supportsRange: supportsRange, suggestedFilename: filename, finalURL: finalURL)
            }
        }

        return try await probeWithRangeGet(url: url, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)
    }

    /// Always uses GET Range: bytes=0-0 (never HEAD), since many S3/CloudFront presigned URLs are GET-only.
    func probeWithRangeGet(url: URL, referer: String?, userAgent: String?, cookieHeader: String? = nil) async throws -> ProbeResult {
        var rangeReq = URLRequest(url: url)
        rangeReq.httpMethod = "GET"
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        rangeReq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        applyHeaders(&rangeReq, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)

        let (_, response) = try await probeSession.data(for: rangeReq)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 410 {
                throw DownloadEngineError.linkExpired(statusCode: http.statusCode)
            }
            let finalURL = http.url ?? url
            let filename = resolveFilename(
                contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
                suggestedFilename: response.suggestedFilename,
                finalURL: finalURL,
                mimeType: http.mimeType
            )
            if http.statusCode == 206,
               let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let total = parseTotalFromContentRange(contentRange) {
                return ProbeResult(totalBytes: total, supportsRange: true, suggestedFilename: filename, finalURL: finalURL)
            }
            return ProbeResult(totalBytes: http.expectedContentLength, supportsRange: false, suggestedFilename: filename, finalURL: finalURL)
        }

        return ProbeResult(totalBytes: -1, supportsRange: false, suggestedFilename: nil, finalURL: url)
    }

    func makeChunks(totalBytes: Int64, threadCount: Int, supportsRange: Bool) -> [ChunkProgress] {
        guard supportsRange, totalBytes > 262_144, threadCount > 1 else {
            let end = totalBytes > 0 ? totalBytes - 1 : -1
            return [ChunkProgress(id: 0, startByte: 0, endByte: end, downloadedBytes: 0, isCompleted: false)]
        }

        let maxUsefulThreads = Int(max(1, totalBytes / 131_072))
        let count = min(min(max(1, threadCount), 32), maxUsefulThreads)
        let chunkSize = totalBytes / Int64(count)
        var result: [ChunkProgress] = []
        var offset: Int64 = 0

        for idx in 0..<count {
            let start = offset
            let end = (idx == count - 1) ? (totalBytes - 1) : (start + chunkSize - 1)
            result.append(ChunkProgress(id: idx, startByte: start, endByte: end, downloadedBytes: 0, isCompleted: false))
            offset = end + 1
        }
        return result
    }

    func downloadedBytesOnDisk(for chunks: [ChunkProgress], in tempDirectory: URL) -> Int64 {
        let fm = FileManager.default
        let mergingURL = tempDirectory.appendingPathComponent(".merging.tmp")
        let mergeStateURL = tempDirectory.appendingPathComponent(".merge_next_index")
        var total: Int64 = 0

        if let nextIndex = readMergeNextIndex(from: mergeStateURL),
           let attrs = try? fm.attributesOfItem(atPath: mergingURL.path),
           let mergedSize = attrs[.size] as? Int64 {
            let sorted = chunks.sorted { $0.startByte < $1.startByte }
            let expectedMergedPrefix: Int64 = nextIndex < sorted.count ? sorted[nextIndex].startByte : sorted.reduce(0) { $0 + $1.totalBytes }
            total += min(mergedSize, expectedMergedPrefix)
            for idx in nextIndex..<sorted.count {
                let partURL = tempDirectory.appendingPathComponent("chunk_\(sorted[idx].id).part")
                if let partAttrs = try? fm.attributesOfItem(atPath: partURL.path),
                   let partSize = partAttrs[.size] as? Int64 {
                    total += sorted[idx].totalBytes > 0 ? min(partSize, sorted[idx].totalBytes) : partSize
                }
            }
            return total
        }

        for chunk in chunks {
            let partURL = tempDirectory.appendingPathComponent("chunk_\(chunk.id).part")
            if let attrs = try? fm.attributesOfItem(atPath: partURL.path),
               let fileSize = attrs[.size] as? Int64 {
                total += chunk.totalBytes > 0 ? min(fileSize, chunk.totalBytes) : fileSize
            }
        }
        return total
    }

    func hasPendingMerge(in tempDirectory: URL) -> Bool {
        let mergeStateURL = tempDirectory.appendingPathComponent(".merge_next_index")
        let mergingURL = tempDirectory.appendingPathComponent(".merging.tmp")
        return FileManager.default.fileExists(atPath: mergeStateURL.path) &&
               FileManager.default.fileExists(atPath: mergingURL.path)
    }

    func download(
        item: DownloadItem,
        tempDirectory: URL,
        destinationDirectory: URL,
        maxRetries: Int,
        enableDynamicStealing: Bool = true,
        speedLimitBytesPerSec: Int64 = 0,
        onChunksInitialized: @escaping @Sendable ([ChunkProgress], Int64, Bool, String?, URL) async -> Void,
        onDownloadStarted: @escaping @Sendable ([ChunkProgress], Int64) async -> Void,
        onProgress: @escaping @Sendable ([ChunkProgress], Int64, Double) async -> Void,
        onMerging: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        if let existingPath = item.localFilePath,
           fm.fileExists(atPath: existingPath),
           let attrs = try? fm.attributesOfItem(atPath: existingPath),
           let existingSize = attrs[.size] as? Int64,
           (item.totalBytes <= 0 || existingSize == item.totalBytes) {
            try? fm.removeItem(at: tempDirectory)
            return URL(fileURLWithPath: existingPath)
        }

        var chunks = item.chunks
        var totalBytes = item.totalBytes
        var supportsRange = item.supportsRange
        var resolvedFilename = item.filename
        var targetURL = item.resolvedURL ?? item.url

        if !chunks.isEmpty && hasPendingMerge(in: tempDirectory) {
            let sorted = chunks.sorted { $0.startByte < $1.startByte }
            return try await finalizeMerge(
                chunks: sorted,
                totalBytes: totalBytes,
                preferredFilename: resolvedFilename,
                tempDirectory: tempDirectory,
                destinationDirectory: destinationDirectory,
                onMerging: onMerging
            )
        }

        if chunks.isEmpty {
            let probeResult = try await probe(
                url: item.url,
                referer: item.referer,
                userAgent: item.userAgent,
                cookieHeader: item.cookieHeader
            )
            totalBytes = probeResult.totalBytes
            supportsRange = probeResult.supportsRange
            targetURL = probeResult.finalURL
            if !item.hasCustomFilename, let discovered = probeResult.suggestedFilename, !discovered.isEmpty {
                resolvedFilename = sanitizeFilename(discovered)
            }
            chunks = makeChunks(totalBytes: totalBytes, threadCount: item.threadCount, supportsRange: supportsRange)
            await onChunksInitialized(chunks, totalBytes, supportsRange, item.hasCustomFilename ? nil : resolvedFilename, targetURL)
        }

        for idx in chunks.indices {
            let partURL = tempDirectory.appendingPathComponent("chunk_\(chunks[idx].id).part")
            if let attrs = try? fm.attributesOfItem(atPath: partURL.path),
               let fileSize = attrs[.size] as? Int64 {
                if supportsRange && chunks[idx].totalBytes > 0 {
                    if fileSize > chunks[idx].totalBytes {
                        if let handle = try? FileHandle(forUpdating: partURL) {
                            try? handle.truncate(atOffset: UInt64(chunks[idx].totalBytes))
                            try? handle.close()
                        }
                        chunks[idx].downloadedBytes = chunks[idx].totalBytes
                        chunks[idx].isCompleted = true
                    } else {
                        chunks[idx].downloadedBytes = fileSize
                        chunks[idx].isCompleted = fileSize == chunks[idx].totalBytes
                    }
                } else if !chunks[idx].isCompleted {
                    try? fm.removeItem(at: partURL)
                    chunks[idx].downloadedBytes = 0
                }
            } else {
                chunks[idx].downloadedBytes = 0
                chunks[idx].isCompleted = false
            }
        }

        let tracker = AtomicProgressTracker(chunks: chunks)
        let initialDownloaded = tracker.totalDownloaded()
        await onDownloadStarted(chunks, initialDownloaded)

        let pendingChunks = chunks.filter { !$0.isCompleted }
        if !pendingChunks.isEmpty {
            let speedTask = Task {
                var lastBytes = tracker.totalDownloaded()
                var lastTime = Date()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    let now = Date()
                    let currentBytes = tracker.totalDownloaded()
                    let dt = now.timeIntervalSince(lastTime)
                    let speed = dt > 0 ? Double(max(0, currentBytes - lastBytes)) / dt : 0
                    lastBytes = currentBytes
                    lastTime = now
                    let snapshot = tracker.snapshot()
                    await onProgress(snapshot, currentBytes, speed)
                }
            }

            defer { speedTask.cancel() }

            let limiter = speedLimitBytesPerSec > 0 ? TokenBucketLimiter(rateBytesPerSec: speedLimitBytesPerSec) : nil
            let streamDelegate = ChunkStreamSession(maxConnections: 32, limiter: limiter)
            defer { streamDelegate.invalidate() }

            try await withThrowingTaskGroup(of: Void.self) { group in
                func launchWorker(for initialChunk: ChunkProgress) {
                    group.addTask {
                        var currentChunk: ChunkProgress? = initialChunk
                        while let chunk = currentChunk {
                            try Task.checkCancellation()
                            try await self.downloadChunkWithRetry(
                                chunkId: chunk.id,
                                supportsRange: supportsRange,
                                url: targetURL,
                                referer: item.referer,
                                userAgent: item.userAgent,
                                cookieHeader: item.cookieHeader,
                                tempDirectory: tempDirectory,
                                maxRetries: maxRetries,
                                streamDelegate: streamDelegate,
                                tracker: tracker
                            )
                            // Dynamic Chunk Stealing: bisect slow tail chunk if >= 2 MB remains
                            if enableDynamicStealing && supportsRange {
                                currentChunk = tracker.stealHalfOfLargestActiveChunk(minRemainingBytes: 2_097_152, cooldownSeconds: 1.5)
                            } else {
                                currentChunk = nil
                            }
                        }
                    }
                }

                for chunk in pendingChunks {
                    launchWorker(for: chunk)
                }
                try await group.waitForAll()
            }
        }

        let finalChunks = tracker.snapshot().sorted { $0.startByte < $1.startByte }
        let finalDownloaded = tracker.totalDownloaded()
        await onProgress(finalChunks, finalDownloaded, 0)

        return try await finalizeMerge(
            chunks: finalChunks,
            totalBytes: totalBytes,
            preferredFilename: resolvedFilename,
            tempDirectory: tempDirectory,
            destinationDirectory: destinationDirectory,
            onMerging: onMerging
        )
    }

    func finalizeMerge(
        chunks: [ChunkProgress],
        totalBytes: Int64,
        preferredFilename: String,
        tempDirectory: URL,
        destinationDirectory: URL,
        onMerging: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let sorted = chunks.sorted { $0.startByte < $1.startByte }
        guard !sorted.isEmpty else {
            throw NSError(domain: "MultiThreadDownloader", code: 2, userInfo: [NSLocalizedDescriptionKey: "No chunks available to merge"])
        }

        await onMerging(0.0)
        try Task.checkCancellation()

        if sorted.count == 1 {
            let singlePart = tempDirectory.appendingPathComponent("chunk_\(sorted[0].id).part")
            guard fm.fileExists(atPath: singlePart.path) else {
                throw NSError(domain: "MultiThreadDownloader", code: 3, userInfo: [NSLocalizedDescriptionKey: "Downloaded file chunk is missing"])
            }
            let outputURL = uniqueFileURL(in: destinationDirectory, preferredName: preferredFilename)
            try fm.moveItem(at: singlePart, to: outputURL)
            await onMerging(1.0)
            try? fm.removeItem(at: tempDirectory)
            return outputURL
        }

        let mergingURL = tempDirectory.appendingPathComponent(".merging.tmp")
        let mergeStateURL = tempDirectory.appendingPathComponent(".merge_next_index")
        let expectedTotal: Int64 = totalBytes > 0 ? totalBytes : sorted.reduce(0) { $0 + $1.totalBytes }

        var nextIndex: Int
        if let savedIndex = readMergeNextIndex(from: mergeStateURL),
           fm.fileExists(atPath: mergingURL.path),
           savedIndex >= 1,
           savedIndex <= sorted.count {
            let requiredOffset: Int64 = savedIndex < sorted.count ? sorted[savedIndex].startByte : expectedTotal
            let currentSize = (try? fm.attributesOfItem(atPath: mergingURL.path)[.size] as? Int64) ?? 0
            if currentSize >= requiredOffset {
                nextIndex = savedIndex
            } else {
                throw NSError(domain: "MultiThreadDownloader", code: 4, userInfo: [NSLocalizedDescriptionKey: "Incomplete merge state on disk; please retry download"])
            }
        } else {
            let chunk0URL = tempDirectory.appendingPathComponent("chunk_\(sorted[0].id).part")
            guard fm.fileExists(atPath: chunk0URL.path) else {
                throw NSError(domain: "MultiThreadDownloader", code: 3, userInfo: [NSLocalizedDescriptionKey: "First chunk is missing on disk"])
            }
            if fm.fileExists(atPath: mergingURL.path) {
                try? fm.removeItem(at: mergingURL)
            }
            try fm.moveItem(at: chunk0URL, to: mergingURL)
            try writeMergeNextIndex(1, to: mergeStateURL)
            nextIndex = 1
        }

        let outHandle = try FileHandle(forUpdating: mergingURL)
        defer { try? outHandle.close() }

        var bytesMerged: Int64 = nextIndex < sorted.count ? sorted[nextIndex].startByte : expectedTotal
        if expectedTotal > 0 {
            await onMerging(min(0.99, Double(bytesMerged) / Double(expectedTotal)))
        }

        var lastReportedBytes = bytesMerged
        let reportIntervalBytes: Int64 = 16 * 1024 * 1024

        for idx in nextIndex..<sorted.count {
            try Task.checkCancellation()
            let chunk = sorted[idx]
            let partURL = tempDirectory.appendingPathComponent("chunk_\(chunk.id).part")
            guard fm.fileExists(atPath: partURL.path) else {
                throw NSError(domain: "MultiThreadDownloader", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing chunk \(chunk.id) during merge"])
            }

            let targetOffset = UInt64(max(0, chunk.startByte))
            try outHandle.truncate(atOffset: targetOffset)
            try outHandle.seek(toFileOffset: targetOffset)
            bytesMerged = chunk.startByte

            let inHandle = try FileHandle(forReadingFrom: partURL)
            var remainingToCopy = chunk.totalBytes > 0 ? chunk.totalBytes : Int64.max
            var eof = false
            while !eof && remainingToCopy > 0 {
                try Task.checkCancellation()
                var blockSize: Int64 = 0
                try autoreleasepool {
                    let readLen = Int(min(Int64(2_097_152), remainingToCopy))
                    let data = try inHandle.read(upToCount: readLen) ?? Data()
                    if data.isEmpty {
                        eof = true
                    } else {
                        try outHandle.write(contentsOf: data)
                        blockSize = Int64(data.count)
                        remainingToCopy -= blockSize
                    }
                }
                bytesMerged += blockSize
                if expectedTotal > 0 && (bytesMerged - lastReportedBytes) >= reportIntervalBytes {
                    lastReportedBytes = bytesMerged
                    await onMerging(min(0.99, Double(bytesMerged) / Double(expectedTotal)))
                }
            }
            try? inHandle.close()

            try writeMergeNextIndex(idx + 1, to: mergeStateURL)
            try? fm.removeItem(at: partURL)
        }

        try? outHandle.synchronize()
        try? outHandle.close()

        if expectedTotal > 0 {
            let finalSize = (try? fm.attributesOfItem(atPath: mergingURL.path)[.size] as? Int64) ?? 0
            guard finalSize == expectedTotal else {
                throw NSError(
                    domain: "MultiThreadDownloader",
                    code: 6,
                    userInfo: [NSLocalizedDescriptionKey: "Merged file size mismatch (\(finalSize) vs expected \(expectedTotal))"]
                )
            }
        }

        let outputURL = uniqueFileURL(in: destinationDirectory, preferredName: preferredFilename)
        try fm.moveItem(at: mergingURL, to: outputURL)
        await onMerging(1.0)
        try? fm.removeItem(at: tempDirectory)
        return outputURL
    }

    private func readMergeNextIndex(from url: URL) -> Int? {
        guard let str = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return Int(str)
    }

    private func writeMergeNextIndex(_ index: Int, to url: URL) throws {
        let data = Data("\(index)".utf8)
        try data.write(to: url, options: .atomic)
    }

    private func downloadChunkWithRetry(
        chunkId: Int,
        supportsRange: Bool,
        url: URL,
        referer: String?,
        userAgent: String?,
        cookieHeader: String?,
        tempDirectory: URL,
        maxRetries: Int,
        streamDelegate: ChunkStreamSession,
        tracker: AtomicProgressTracker
    ) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                try await downloadSingleChunk(
                    chunkId: chunkId,
                    supportsRange: supportsRange,
                    url: url,
                    referer: referer,
                    userAgent: userAgent,
                    cookieHeader: cookieHeader,
                    tempDirectory: tempDirectory,
                    streamDelegate: streamDelegate,
                    tracker: tracker
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let engineErr as DownloadEngineError {
                // Never retry expired links; surface immediately for Refresh Link
                throw engineErr
            } catch {
                attempt += 1
                if attempt > maxRetries {
                    throw error
                }
                let jitter = UInt64.random(in: 150_000_000...500_000_000)
                let backoffNs = UInt64(min(attempt * 1_000_000_000, 4_000_000_000)) + jitter
                try await Task.sleep(nanoseconds: backoffNs)
            }
        }
    }

    private func downloadSingleChunk(
        chunkId: Int,
        supportsRange: Bool,
        url: URL,
        referer: String?,
        userAgent: String?,
        cookieHeader: String?,
        tempDirectory: URL,
        streamDelegate: ChunkStreamSession,
        tracker: AtomicProgressTracker
    ) async throws {
        let fm = FileManager.default
        guard let initialChunk = tracker.chunk(for: chunkId) else { return }
        let startByte = initialChunk.startByte
        let initialEndByte = initialChunk.endByte

        let partURL = tempDirectory.appendingPathComponent("chunk_\(chunkId).part")
        let expectsPartialContent = supportsRange && initialEndByte >= startByte

        var alreadyDownloaded: Int64 = 0
        if fm.fileExists(atPath: partURL.path),
           let attrs = try? fm.attributesOfItem(atPath: partURL.path),
           let diskSize = attrs[.size] as? Int64 {
            alreadyDownloaded = diskSize
        }

        if expectsPartialContent {
            let currentTargetSize = tracker.chunk(for: chunkId)?.totalBytes ?? initialChunk.totalBytes
            if alreadyDownloaded >= currentTargetSize {
                if alreadyDownloaded > currentTargetSize, let h = try? FileHandle(forUpdating: partURL) {
                    try? h.truncate(atOffset: UInt64(currentTargetSize))
                    try? h.close()
                }
                tracker.setBytes(currentTargetSize, for: chunkId)
                tracker.markCompleted(chunkId)
                return
            }
            tracker.setBytes(alreadyDownloaded, for: chunkId)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        applyHeaders(&request, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)

        if expectsPartialContent {
            let rangeStart = startByte + alreadyDownloaded
            let currentEnd = tracker.chunk(for: chunkId)?.endByte ?? initialEndByte
            request.setValue("bytes=\(rangeStart)-\(currentEnd)", forHTTPHeaderField: "Range")
        }

        if !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
        }

        let handle = try FileHandle(forUpdating: partURL)
        defer { try? handle.close() }

        if expectsPartialContent {
            try handle.truncate(atOffset: UInt64(alreadyDownloaded))
            try handle.seekToEnd()
        } else {
            try handle.truncate(atOffset: 0)
            tracker.resetChunk(chunkId)
        }

        var writtenInChunk = alreadyDownloaded

        try await streamDelegate.stream(
            request: request,
            requirePartialContent: expectsPartialContent && (startByte + alreadyDownloaded) > 0
        ) { data in
            if expectsPartialContent {
                // Dynamic Chunk Stealing clamp: if another worker bisected our endByte, stop cleanly at new boundary
                let targetSize = tracker.chunk(for: chunkId)?.totalBytes ?? initialChunk.totalBytes
                let remainingAllowed = targetSize - writtenInChunk
                if remainingAllowed <= 0 {
                    return true // stop stream cleanly
                }
                let slice = Int64(data.count) > remainingAllowed ? data.prefix(Int(remainingAllowed)) : data
                try handle.write(contentsOf: slice)
                writtenInChunk += Int64(slice.count)
                tracker.setBytes(writtenInChunk, for: chunkId)
                return writtenInChunk >= targetSize
            } else {
                try handle.write(contentsOf: data)
                writtenInChunk += Int64(data.count)
                tracker.addBytes(Int64(data.count), to: chunkId)
                return false
            }
        }

        try? handle.synchronize()

        if expectsPartialContent {
            let expectedFinalSize = tracker.chunk(for: chunkId)?.totalBytes ?? initialChunk.totalBytes
            let finalSize = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
            if finalSize < expectedFinalSize {
                tracker.setBytes(finalSize, for: chunkId)
                throw URLError(.networkConnectionLost)
            }
            if finalSize > expectedFinalSize {
                try handle.truncate(atOffset: UInt64(expectedFinalSize))
                tracker.setBytes(expectedFinalSize, for: chunkId)
            }
        }

        tracker.markCompleted(chunkId)
    }

    private func applyHeaders(_ request: inout URLRequest, referer: String?, userAgent: String?, cookieHeader: String?) {
        if let ua = userAgent, !ua.isEmpty {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        } else {
            request.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent"
            )
        }
        if let referer, !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
    }

    func resolveFilename(
        contentDisposition: String?,
        suggestedFilename: String?,
        finalURL: URL,
        mimeType: String?
    ) -> String? {
        var candidate = parseContentDisposition(contentDisposition)

        if candidate == nil || isGenericFilename(candidate!) {
            let urlName = finalURL.lastPathComponent.removingPercentEncoding ?? finalURL.lastPathComponent
            if !urlName.isEmpty && urlName != "/" && !isGenericFilename(urlName) {
                candidate = urlName
            }
        }

        if (candidate == nil || isGenericFilename(candidate!)),
           let suggested = suggestedFilename?.removingPercentEncoding ?? suggestedFilename,
           !suggested.isEmpty,
           suggested.lowercased() != "unknown",
           !isGenericFilename(suggested) {
            candidate = suggested
        }

        if candidate == nil {
            let fallback = finalURL.lastPathComponent.removingPercentEncoding ?? finalURL.lastPathComponent
            if !fallback.isEmpty && fallback != "/" {
                candidate = fallback
            }
        }

        guard var finalName = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !finalName.isEmpty else {
            return nil
        }

        if let qIdx = finalName.firstIndex(of: "?") {
            finalName = String(finalName[..<qIdx])
        }

        let ext = (finalName as NSString).pathExtension
        if ext.isEmpty, let mime = mimeType?.lowercased(), !mime.isEmpty,
           mime != "application/octet-stream", mime != "binary/octet-stream" {
            if let preferredExt = UTType(mimeType: mime)?.preferredFilenameExtension {
                finalName = "\(finalName).\(preferredExt)"
            }
        }

        return sanitizeFilename(finalName)
    }

    func parseContentDisposition(_ header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        let parts = header.components(separatedBy: ";")

        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename*=") {
                var value = String(trimmed.dropFirst("filename*=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if let range = value.range(of: "''") {
                    value = String(value[range.upperBound...])
                }
                if let decoded = value.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
                if !value.isEmpty { return value }
            }
        }

        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename=") {
                let value = String(trimmed.dropFirst("filename=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if let decoded = value.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
                if !value.isEmpty { return value }
            }
        }

        return nil
    }

    private func isGenericFilename(_ name: String) -> Bool {
        let lower = (name as NSString).deletingPathExtension.lowercased()
        let generic: Set<String> = ["download", "dl", "file", "get", "index", "stream", "videoplayback", "media", "unknown", "uc"]
        return generic.contains(lower) || lower.isEmpty
    }

    private func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: ":/\\?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "download_\(Int(Date().timeIntervalSince1970))" : cleaned
    }

    private func parseTotalFromContentRange(_ header: String) -> Int64? {
        guard let slash = header.lastIndex(of: "/") else { return nil }
        let totalStr = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        return Int64(totalStr)
    }

    private func uniqueFileURL(in directory: URL, preferredName: String) -> URL {
        let sanitized = sanitizeFilename(preferredName)
        var candidate = directory.appendingPathComponent(sanitized)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }
}

final class TokenBucketLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private let rateBytesPerSec: Double
    private let burstBytes: Double
    private var tokens: Double
    private var lastRefill: Date

    init(rateBytesPerSec: Int64) {
        self.rateBytesPerSec = max(65_536.0, Double(rateBytesPerSec))
        self.burstBytes = max(131_072.0, self.rateBytesPerSec * 0.5)
        self.tokens = self.burstBytes
        self.lastRefill = Date()
    }

    /// Consumes bytes and returns a non-zero delay (in seconds) if the caller should temporarily suspend reads.
    func consume(bytes: Int) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastRefill)
        if elapsed > 0 {
            tokens = min(burstBytes, tokens + elapsed * rateBytesPerSec)
            lastRefill = now
        }
        tokens -= Double(bytes)
        if tokens < 0 {
            return min(1.5, (-tokens) / rateBytesPerSec)
        }
        return 0
    }
}

private final class ChunkStreamSession: NSObject, URLSessionDataDelegate {
    private struct TaskHandler {
        let onData: (Data) throws -> Bool
        let requirePartialContent: Bool
        let continuation: CheckedContinuation<Void, Error>
        var failedError: Error?
        var completedEarly: Bool = false
    }

    private let lock = NSLock()
    private var handlers: [Int: TaskHandler] = [:]
    private let limiter: TokenBucketLimiter?
    private var session: URLSession!

    init(maxConnections: Int, limiter: TokenBucketLimiter? = nil) {
        self.limiter = limiter
        super.init()
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = maxConnections
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60 * 60 * 6
        config.waitsForConnectivity = true
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = maxConnections
        queue.qualityOfService = .userInitiated
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    /// Streams data; return `true` from `onData` to stop cleanly once a dynamically shrunk chunk boundary is reached.
    func stream(request: URLRequest, requirePartialContent: Bool = false, onData: @escaping (Data) throws -> Bool) async throws {
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                handlers[task.taskIdentifier] = TaskHandler(
                    onData: onData,
                    requirePartialContent: requirePartialContent,
                    continuation: continuation,
                    failedError: nil,
                    completedEarly: false
                )
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        let require206 = handlers[dataTask.taskIdentifier]?.requirePartialContent ?? false
        lock.unlock()

        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 410 {
                lock.lock()
                handlers[dataTask.taskIdentifier]?.failedError = DownloadEngineError.linkExpired(statusCode: http.statusCode)
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if !(200...299).contains(http.statusCode) {
                lock.lock()
                handlers[dataTask.taskIdentifier]?.failedError = URLError(.badServerResponse)
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if require206 && http.statusCode != 206 {
                lock.lock()
                handlers[dataTask.taskIdentifier]?.failedError = NSError(
                    domain: "MultiThreadDownloader",
                    code: 7,
                    userInfo: [NSLocalizedDescriptionKey: "Server ignored Range header (HTTP \(http.statusCode))"]
                )
                lock.unlock()
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let handler = handlers[dataTask.taskIdentifier]
        lock.unlock()
        guard let handler else { return }

        do {
            let shouldStopCleanly = try handler.onData(data)
            if shouldStopCleanly {
                lock.lock()
                handlers[dataTask.taskIdentifier]?.completedEarly = true
                lock.unlock()
                dataTask.cancel()
                return
            }
            if let limiter {
                let delay = limiter.consume(bytes: data.count)
                if delay > 0.02 {
                    dataTask.suspend()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                        dataTask.resume()
                    }
                }
            }
        } catch {
            lock.lock()
            handlers[dataTask.taskIdentifier]?.failedError = error
            lock.unlock()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let handler = handlers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let handler else { return }

        if let writeErr = handler.failedError {
            handler.continuation.resume(throwing: writeErr)
        } else if handler.completedEarly {
            handler.continuation.resume(returning: ())
        } else if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                handler.continuation.resume(throwing: CancellationError())
            } else {
                handler.continuation.resume(throwing: error)
            }
        } else {
            handler.continuation.resume(returning: ())
        }
    }
}

final class AtomicProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [ChunkProgress]
    private var lastStealAt: Date = .distantPast
    private var nextChunkId: Int

    init(chunks: [ChunkProgress]) {
        self.chunks = chunks
        self.nextChunkId = (chunks.map(\.id).max() ?? -1) + 1
    }

    func chunk(for id: Int) -> ChunkProgress? {
        lock.lock()
        let found = chunks.first(where: { $0.id == id })
        lock.unlock()
        return found
    }

    func setBytes(_ count: Int64, for id: Int) {
        lock.lock()
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].downloadedBytes = count
        }
        lock.unlock()
    }

    func resetChunk(_ id: Int) {
        lock.lock()
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].downloadedBytes = 0
            chunks[idx].isCompleted = false
        }
        lock.unlock()
    }

    func addBytes(_ count: Int64, to id: Int) {
        lock.lock()
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].downloadedBytes += count
        }
        lock.unlock()
    }

    func markCompleted(_ id: Int) {
        lock.lock()
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].isCompleted = true
        }
        lock.unlock()
    }

    /// Bisects the largest remaining active chunk (RFC 9110 inclusive bounds) for 5G dynamic chunk stealing.
    func stealHalfOfLargestActiveChunk(minRemainingBytes: Int64, cooldownSeconds: TimeInterval) -> ChunkProgress? {
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        guard now.timeIntervalSince(lastStealAt) >= cooldownSeconds else { return nil }
        guard chunks.count < 64 else { return nil }

        var bestIdx: Int?
        var bestRemaining: Int64 = 0

        for idx in chunks.indices where !chunks[idx].isCompleted {
            let total = chunks[idx].totalBytes
            let remaining = total - chunks[idx].downloadedBytes
            if remaining >= minRemainingBytes && remaining > bestRemaining {
                bestRemaining = remaining
                bestIdx = idx
            }
        }

        guard let victimIdx = bestIdx else { return nil }
        let victim = chunks[victimIdx]
        let cursor = victim.startByte + victim.downloadedBytes
        let remaining = (victim.endByte - cursor) + 1
        guard remaining >= minRemainingBytes else { return nil }

        let half = remaining / 2
        let splitPoint = cursor + half
        guard splitPoint > cursor && splitPoint <= victim.endByte else { return nil }

        let oldEnd = victim.endByte
        chunks[victimIdx].endByte = splitPoint - 1

        let stolen = ChunkProgress(
            id: nextChunkId,
            startByte: splitPoint,
            endByte: oldEnd,
            downloadedBytes: 0,
            isCompleted: false
        )
        nextChunkId += 1
        chunks.append(stolen)
        lastStealAt = now
        return stolen
    }

    func totalDownloaded() -> Int64 {
        lock.lock()
        let sum = chunks.reduce(Int64(0)) { $0 + $1.downloadedBytes }
        lock.unlock()
        return sum
    }

    func snapshot() -> [ChunkProgress] {
        lock.lock()
        let copy = chunks
        lock.unlock()
        return copy
    }
}
