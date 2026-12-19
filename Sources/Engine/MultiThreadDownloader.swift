import Foundation
import UniformTypeIdentifiers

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

        // Fallback: GET Range: bytes=0-0
        var rangeReq = URLRequest(url: url)
        rangeReq.httpMethod = "GET"
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        applyHeaders(&rangeReq, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)

        let (_, response) = try await probeSession.data(for: rangeReq)
        if let http = response as? HTTPURLResponse {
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
            let sorted = chunks.sorted { $0.id < $1.id }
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
        onChunksInitialized: @escaping @Sendable ([ChunkProgress], Int64, Bool, String?, URL) async -> Void,
        onDownloadStarted: @escaping @Sendable ([ChunkProgress], Int64) async -> Void,
        onProgress: @escaping @Sendable ([ChunkProgress], Int64, Double) async -> Void,
        onMerging: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        // Guard against duplicating an already-finalized download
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

        // If an interrupted merge is already in progress, skip probing/downloading and finish the merge directly
        if !chunks.isEmpty && hasPendingMerge(in: tempDirectory) {
            let sorted = chunks.sorted { $0.id < $1.id }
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

        // Reconcile chunk progress against actual .part files on disk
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
        // Always transition out of .probing into .downloading on both fresh and resumed downloads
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

            let streamDelegate = ChunkStreamSession(maxConnections: 32)
            defer { streamDelegate.invalidate() }

            try await withThrowingTaskGroup(of: Void.self) { group in
                for chunk in pendingChunks {
                    group.addTask {
                        try await self.downloadChunkWithRetry(
                            chunk: chunk,
                            url: targetURL,
                            supportsRange: supportsRange,
                            referer: item.referer,
                            userAgent: item.userAgent,
                            cookieHeader: item.cookieHeader,
                            tempDirectory: tempDirectory,
                            maxRetries: maxRetries,
                            streamDelegate: streamDelegate,
                            tracker: tracker
                        )
                    }
                }
                try await group.waitForAll()
            }
        }

        let finalChunks = tracker.snapshot().sorted { $0.id < $1.id }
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

    /// Resumable, atomic, low-disk-space chunk merger.
    /// Moves chunk_0 to a hidden `.merging.tmp` inside `tempDirectory`, appends remaining chunks in 2 MB
    /// `autoreleasepool` blocks while deleting each merged `.part` immediately, and moves the finished
    /// file atomically into `destinationDirectory` only once complete.
    func finalizeMerge(
        chunks: [ChunkProgress],
        totalBytes: Int64,
        preferredFilename: String,
        tempDirectory: URL,
        destinationDirectory: URL,
        onMerging: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        let sorted = chunks.sorted { $0.id < $1.id }
        guard !sorted.isEmpty else {
            throw NSError(domain: "MultiThreadDownloader", code: 2, userInfo: [NSLocalizedDescriptionKey: "No chunks available to merge"])
        }

        await onMerging(0.0)
        try Task.checkCancellation()

        // Fast path: single chunk — zero-copy atomic move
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
            // Fresh merge: promote chunk_0.part -> .merging.tmp in-place (zero extra disk copy for chunk 0)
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
        let reportIntervalBytes: Int64 = 16 * 1024 * 1024 // report every 16 MB

        for idx in nextIndex..<sorted.count {
            try Task.checkCancellation()
            let chunk = sorted[idx]
            let partURL = tempDirectory.appendingPathComponent("chunk_\(chunk.id).part")
            guard fm.fileExists(atPath: partURL.path) else {
                throw NSError(domain: "MultiThreadDownloader", code: 5, userInfo: [NSLocalizedDescriptionKey: "Missing chunk \(chunk.id) during merge"])
            }

            // Ensure exact write offset so an interrupted previous attempt never duplicates bytes
            let targetOffset = UInt64(max(0, chunk.startByte))
            try outHandle.truncate(atOffset: targetOffset)
            try outHandle.seek(toFileOffset: targetOffset)
            bytesMerged = chunk.startByte

            let inHandle = try FileHandle(forReadingFrom: partURL)
            var eof = false
            while !eof {
                try Task.checkCancellation()
                var blockSize: Int64 = 0
                try autoreleasepool {
                    let data = try inHandle.read(upToCount: 2_097_152) ?? Data()
                    if data.isEmpty {
                        eof = true
                    } else {
                        try outHandle.write(contentsOf: data)
                        blockSize = Int64(data.count)
                    }
                }
                bytesMerged += blockSize
                if expectedTotal > 0 && (bytesMerged - lastReportedBytes) >= reportIntervalBytes {
                    lastReportedBytes = bytesMerged
                    await onMerging(min(0.99, Double(bytesMerged) / Double(expectedTotal)))
                }
            }
            try? inHandle.close()

            // Checkpoint progress and free chunk space immediately
            try writeMergeNextIndex(idx + 1, to: mergeStateURL)
            try? fm.removeItem(at: partURL)
        }

        try? outHandle.synchronize()
        try? outHandle.close()

        // Verify final merged file size before exposing in Documents/Downloads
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
        chunk: ChunkProgress,
        url: URL,
        supportsRange: Bool,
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
                    chunkId: chunk.id,
                    startByte: chunk.startByte,
                    endByte: chunk.endByte,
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
        startByte: Int64,
        endByte: Int64,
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
        let partURL = tempDirectory.appendingPathComponent("chunk_\(chunkId).part")
        let expectedChunkSize: Int64 = (endByte >= startByte) ? (endByte - startByte + 1) : -1

        // Trust actual on-disk size before issuing range request
        var alreadyDownloaded: Int64 = 0
        if fm.fileExists(atPath: partURL.path),
           let attrs = try? fm.attributesOfItem(atPath: partURL.path),
           let diskSize = attrs[.size] as? Int64 {
            alreadyDownloaded = diskSize
        }

        if supportsRange && expectedChunkSize > 0 {
            if alreadyDownloaded >= expectedChunkSize {
                if alreadyDownloaded > expectedChunkSize, let h = try? FileHandle(forUpdating: partURL) {
                    try? h.truncate(atOffset: UInt64(expectedChunkSize))
                    try? h.close()
                }
                tracker.setBytes(expectedChunkSize, for: chunkId)
                tracker.markCompleted(chunkId)
                return
            }
            tracker.setBytes(alreadyDownloaded, for: chunkId)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyHeaders(&request, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)

        let expectsPartialContent = supportsRange && expectedChunkSize > 0
        if expectsPartialContent {
            let rangeStart = startByte + alreadyDownloaded
            request.setValue("bytes=\(rangeStart)-\(endByte)", forHTTPHeaderField: "Range")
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

        try await streamDelegate.stream(request: request, requirePartialContent: expectsPartialContent && (startByte + alreadyDownloaded) > 0) { data in
            try handle.write(contentsOf: data)
            tracker.addBytes(Int64(data.count), to: chunkId)
        }

        try? handle.synchronize()

        // Strictly verify received byte count before marking chunk complete
        if expectsPartialContent {
            let finalSize = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? Int64) ?? 0
            if finalSize < expectedChunkSize {
                tracker.setBytes(finalSize, for: chunkId)
                throw URLError(.networkConnectionLost)
            }
            if finalSize > expectedChunkSize {
                try handle.truncate(atOffset: UInt64(expectedChunkSize))
                tracker.setBytes(expectedChunkSize, for: chunkId)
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

private final class ChunkStreamSession: NSObject, URLSessionDataDelegate {
    private struct TaskHandler {
        let onData: (Data) throws -> Void
        let requirePartialContent: Bool
        let continuation: CheckedContinuation<Void, Error>
        var failedError: Error?
    }

    private let lock = NSLock()
    private var handlers: [Int: TaskHandler] = [:]
    private var session: URLSession!

    init(maxConnections: Int) {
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

    func stream(request: URLRequest, requirePartialContent: Bool = false, onData: @escaping (Data) throws -> Void) async throws {
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                handlers[task.taskIdentifier] = TaskHandler(
                    onData: onData,
                    requirePartialContent: requirePartialContent,
                    continuation: continuation,
                    failedError: nil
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
            try handler.onData(data)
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

private final class AtomicProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [ChunkProgress]

    init(chunks: [ChunkProgress]) {
        self.chunks = chunks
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
