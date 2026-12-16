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

    func probe(url: URL, referer: String?, userAgent: String?) async throws -> ProbeResult {
        var headReq = URLRequest(url: url)
        headReq.httpMethod = "HEAD"
        applyHeaders(&headReq, referer: referer, userAgent: userAgent)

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

        // Fallback: GET Range: bytes=0-0 (handles servers that block HEAD or hide Content-Disposition on HEAD)
        var rangeReq = URLRequest(url: url)
        rangeReq.httpMethod = "GET"
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        applyHeaders(&rangeReq, referer: referer, userAgent: userAgent)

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

        // Ensure each chunk is at least 128 KB so tiny files don't waste overhead,
        // while 4 MB+ files immediately saturate all 32 threads on 5G.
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

    func download(
        item: DownloadItem,
        tempDirectory: URL,
        destinationDirectory: URL,
        maxRetries: Int,
        onChunksInitialized: @escaping @Sendable ([ChunkProgress], Int64, Bool, String?) async -> Void,
        onProgress: @escaping @Sendable ([ChunkProgress], Int64, Double) async -> Void
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        var chunks = item.chunks
        var totalBytes = item.totalBytes
        var supportsRange = item.supportsRange
        var resolvedFilename = item.filename
        var targetURL = item.url

        if chunks.isEmpty {
            let probeResult = try await probe(url: item.url, referer: item.referer, userAgent: item.userAgent)
            totalBytes = probeResult.totalBytes
            supportsRange = probeResult.supportsRange
            targetURL = probeResult.finalURL
            if !item.hasCustomFilename, let discovered = probeResult.suggestedFilename, !discovered.isEmpty {
                resolvedFilename = sanitizeFilename(discovered)
            }
            chunks = makeChunks(totalBytes: totalBytes, threadCount: item.threadCount, supportsRange: supportsRange)
            await onChunksInitialized(chunks, totalBytes, supportsRange, item.hasCustomFilename ? nil : resolvedFilename)
        }

        // Sync existing partial file sizes on disk before resuming
        for idx in chunks.indices {
            let partURL = tempDirectory.appendingPathComponent("chunk_\(chunks[idx].id).part")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
               let fileSize = attrs[.size] as? Int64 {
                if supportsRange && chunks[idx].totalBytes > 0 {
                    chunks[idx].downloadedBytes = min(fileSize, chunks[idx].totalBytes)
                    chunks[idx].isCompleted = chunks[idx].downloadedBytes >= chunks[idx].totalBytes
                } else if !chunks[idx].isCompleted {
                    try? FileManager.default.removeItem(at: partURL)
                    chunks[idx].downloadedBytes = 0
                }
            } else {
                chunks[idx].downloadedBytes = 0
                chunks[idx].isCompleted = false
            }
        }

        let state = ProgressCoordinator(chunks: chunks)

        // Speed reporting loop
        let speedTask = Task {
            var lastBytes = await state.totalDownloaded()
            var lastTime = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 350_000_000)
                let now = Date()
                let currentBytes = await state.totalDownloaded()
                let dt = now.timeIntervalSince(lastTime)
                let speed = dt > 0 ? Double(max(0, currentBytes - lastBytes)) / dt : 0
                lastBytes = currentBytes
                lastTime = now
                let snapshot = await state.snapshot()
                await onProgress(snapshot, currentBytes, speed)
            }
        }

        defer { speedTask.cancel() }

        // Dedicated high-throughput delegate session supporting 32 parallel connections
        // and native Data-buffer streaming (no byte-by-byte Swift overhead).
        let streamDelegate = ChunkStreamSession(maxConnections: 32)
        defer { streamDelegate.invalidate() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for chunk in chunks where !chunk.isCompleted {
                group.addTask {
                    try await self.downloadChunkWithRetry(
                        chunk: chunk,
                        url: targetURL,
                        supportsRange: supportsRange,
                        referer: item.referer,
                        userAgent: item.userAgent,
                        tempDirectory: tempDirectory,
                        maxRetries: maxRetries,
                        streamDelegate: streamDelegate,
                        state: state
                    )
                }
            }
            try await group.waitForAll()
        }

        let finalChunks = await state.snapshot()
        let finalDownloaded = await state.totalDownloaded()
        await onProgress(finalChunks, finalDownloaded, 0)

        let outputURL = uniqueFileURL(in: destinationDirectory, preferredName: resolvedFilename)
        try mergeChunks(chunks: finalChunks, tempDirectory: tempDirectory, outputURL: outputURL)
        try? FileManager.default.removeItem(at: tempDirectory)
        return outputURL
    }

    private func downloadChunkWithRetry(
        chunk: ChunkProgress,
        url: URL,
        supportsRange: Bool,
        referer: String?,
        userAgent: String?,
        tempDirectory: URL,
        maxRetries: Int,
        streamDelegate: ChunkStreamSession,
        state: ProgressCoordinator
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
                    tempDirectory: tempDirectory,
                    streamDelegate: streamDelegate,
                    state: state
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
        tempDirectory: URL,
        streamDelegate: ChunkStreamSession,
        state: ProgressCoordinator
    ) async throws {
        let partURL = tempDirectory.appendingPathComponent("chunk_\(chunkId).part")
        let alreadyDownloaded = await state.downloadedForChunk(chunkId)

        if supportsRange && endByte >= startByte && (startByte + alreadyDownloaded) > endByte {
            await state.markCompleted(chunkId)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyHeaders(&request, referer: referer, userAgent: userAgent)

        if supportsRange && endByte >= startByte {
            let rangeStart = startByte + alreadyDownloaded
            request.setValue("bytes=\(rangeStart)-\(endByte)", forHTTPHeaderField: "Range")
        }

        if !FileManager.default.fileExists(atPath: partURL.path) {
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        }

        let handle = try FileHandle(forUpdating: partURL)
        defer { try? handle.close() }

        if supportsRange {
            try handle.seekToEnd()
        } else {
            try handle.truncate(atOffset: 0)
            await state.resetChunk(chunkId)
        }

        try await streamDelegate.stream(request: request) { data in
            try handle.write(contentsOf: data)
            Task {
                await state.addBytes(Int64(data.count), to: chunkId)
            }
        }

        await state.markCompleted(chunkId)
    }

    private func mergeChunks(chunks: [ChunkProgress], tempDirectory: URL, outputURL: URL) throws {
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: outputURL)
        defer { try? outHandle.close() }

        let sorted = chunks.sorted { $0.id < $1.id }
        for chunk in sorted {
            let partURL = tempDirectory.appendingPathComponent("chunk_\(chunk.id).part")
            guard FileManager.default.fileExists(atPath: partURL.path) else { continue }
            let inHandle = try FileHandle(forReadingFrom: partURL)
            defer { try? inHandle.close() }

            while true {
                let data = try inHandle.read(upToCount: 2_097_152) ?? Data()
                if data.isEmpty { break }
                try outHandle.write(contentsOf: data)
            }
        }
    }

    private func applyHeaders(_ request: inout URLRequest, referer: String?, userAgent: String?) {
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
    }

    func resolveFilename(
        contentDisposition: String?,
        suggestedFilename: String?,
        finalURL: URL,
        mimeType: String?
    ) -> String? {
        // 1. Highest priority: Content-Disposition (RFC 5987 filename* or standard filename=)
        var candidate = parseContentDisposition(contentDisposition)

        // 2. Next: final redirected URL's lastPathComponent (if meaningful)
        if candidate == nil || isGenericFilename(candidate!) {
            let urlName = finalURL.lastPathComponent.removingPercentEncoding ?? finalURL.lastPathComponent
            if !urlName.isEmpty && urlName != "/" && !isGenericFilename(urlName) {
                candidate = urlName
            }
        }

        // 3. Next: URLResponse.suggestedFilename (often ignores Content-Disposition UTF-8, good fallback)
        if (candidate == nil || isGenericFilename(candidate!)),
           let suggested = suggestedFilename?.removingPercentEncoding ?? suggestedFilename,
           !suggested.isEmpty,
           suggested.lowercased() != "unknown",
           !isGenericFilename(suggested) {
            candidate = suggested
        }

        // 4. Fallback to finalURL lastPathComponent even if generic
        if candidate == nil {
            let fallback = finalURL.lastPathComponent.removingPercentEncoding ?? finalURL.lastPathComponent
            if !fallback.isEmpty && fallback != "/" {
                candidate = fallback
            }
        }

        guard var finalName = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !finalName.isEmpty else {
            return nil
        }

        // Strip stray query params if any leaked into filename
        if let qIdx = finalName.firstIndex(of: "?") {
            finalName = String(finalName[..<qIdx])
        }

        // Append extension from MIME type if missing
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

        // Prefer RFC 5987 filename*=UTF-8''...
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

        // Standard filename="..."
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

/// High-throughput URLSessionDataDelegate wrapper that streams native Data buffers
/// directly to disk without per-byte AsyncBytes iteration overhead.
private final class ChunkStreamSession: NSObject, URLSessionDataDelegate {
    private struct TaskHandler {
        let onData: (Data) throws -> Void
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

    func stream(request: URLRequest, onData: @escaping (Data) throws -> Void) async throws {
        let task = session.dataTask(with: request)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                handlers[task.taskIdentifier] = TaskHandler(onData: onData, continuation: continuation, failedError: nil)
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
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            lock.lock()
            handlers[dataTask.taskIdentifier]?.failedError = URLError(.badServerResponse)
            lock.unlock()
            completionHandler(.cancel)
            return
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

private actor ProgressCoordinator {
    private var chunks: [ChunkProgress]

    init(chunks: [ChunkProgress]) {
        self.chunks = chunks
    }

    func downloadedForChunk(_ id: Int) -> Int64 {
        chunks.first(where: { $0.id == id })?.downloadedBytes ?? 0
    }

    func resetChunk(_ id: Int) {
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].downloadedBytes = 0
            chunks[idx].isCompleted = false
        }
    }

    func addBytes(_ count: Int64, to id: Int) {
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].downloadedBytes += count
        }
    }

    func markCompleted(_ id: Int) {
        if let idx = chunks.firstIndex(where: { $0.id == id }) {
            chunks[idx].isCompleted = true
        }
    }

    func totalDownloaded() -> Int64 {
        chunks.reduce(0) { $0 + $1.downloadedBytes }
    }

    func snapshot() -> [ChunkProgress] {
        chunks
    }
}
