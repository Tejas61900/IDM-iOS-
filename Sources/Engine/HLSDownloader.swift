import Foundation
import CommonCrypto

struct HLSPlaylist {
    let initSegmentURL: URL?
    let segments: [HLSSegment]
    let isFMP4: Bool
}

struct HLSSegment {
    let index: Int
    let url: URL
    let keyURL: URL?
    let iv: Data?
}

final class HLSDownloader {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForRequest = 30
        config.waitsForConnectivity = true
        self.session = URLSession(configuration: config)
    }

    func fetchVariants(from url: URL, referer: String?, userAgent: String?, cookieHeader: String? = nil) async throws -> [HLSVariant] {
        let text = try await fetchText(url: url, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)
        return parseMasterPlaylist(text, baseURL: url)
    }

    func parseMasterPlaylist(_ text: String, baseURL: URL) -> [HLSVariant] {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var variants: [HLSVariant] = []

        for (idx, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") {
            let attrs = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
            let bandwidth = extractIntAttribute("BANDWIDTH", from: attrs) ?? 0
            let resolution = extractStringAttribute("RESOLUTION", from: attrs)

            var nextIdx = idx + 1
            while nextIdx < lines.count && (lines[nextIdx].isEmpty || lines[nextIdx].hasPrefix("#")) {
                nextIdx += 1
            }
            if nextIdx < lines.count, let resolved = URL(string: lines[nextIdx], relativeTo: baseURL)?.absoluteURL {
                let mbps = String(format: "%.1f Mbps", Double(bandwidth) / 1_000_000.0)
                let label = resolution != nil ? "\(resolution!) (\(mbps))" : mbps
                variants.append(HLSVariant(url: resolved, bandwidth: bandwidth, resolution: resolution, label: label))
            }
        }

        return variants.sorted { $0.bandwidth > $1.bandwidth }
    }

    func parseMediaPlaylist(_ text: String, baseURL: URL) -> HLSPlaylist {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var segments: [HLSSegment] = []
        var initURL: URL?
        var currentKeyURL: URL?
        var currentIV: Data?
        var mediaSequence = 0
        var isFMP4 = false

        for line in lines {
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let val = line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)
                mediaSequence = Int(val) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = extractQuotedAttribute("URI", from: line),
                   let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    initURL = resolved
                    isFMP4 = true
                }
            } else if line.hasPrefix("#EXT-X-KEY:") {
                if line.contains("METHOD=NONE") {
                    currentKeyURL = nil
                    currentIV = nil
                } else if line.contains("METHOD=AES-128"),
                          let uri = extractQuotedAttribute("URI", from: line),
                          let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    currentKeyURL = resolved
                    if let ivHex = extractStringAttribute("IV", from: line) {
                        currentIV = parseHexIV(ivHex)
                    } else {
                        currentIV = nil
                    }
                }
            } else if !line.isEmpty && !line.hasPrefix("#") {
                if let segURL = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                    if segURL.pathExtension.lowercased() == "m4s" || segURL.pathExtension.lowercased() == "mp4" {
                        isFMP4 = true
                    }
                    let seq = mediaSequence + segments.count
                    let iv = currentIV ?? defaultIV(for: seq)
                    segments.append(HLSSegment(index: segments.count, url: segURL, keyURL: currentKeyURL, iv: iv))
                }
            }
        }

        return HLSPlaylist(initSegmentURL: initURL, segments: segments, isFMP4: isFMP4)
    }

    func download(
        item: DownloadItem,
        tempDirectory: URL,
        destinationDirectory: URL,
        onProgress: @escaping @Sendable (Int, Int, Int64, Double) async -> Void,
        onMerging: @escaping @Sendable (Double) async -> Void = { _ in }
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)

        var playlistURL = item.url
        var text = try await fetchText(url: playlistURL, referer: item.referer, userAgent: item.userAgent, cookieHeader: item.cookieHeader)

        let variants = parseMasterPlaylist(text, baseURL: playlistURL)
        if let best = variants.first {
            playlistURL = best.url
            text = try await fetchText(url: playlistURL, referer: item.referer, userAgent: item.userAgent, cookieHeader: item.cookieHeader)
        }

        let playlist = parseMediaPlaylist(text, baseURL: playlistURL)
        guard !playlist.segments.isEmpty else {
            throw NSError(domain: "HLSDownloader", code: 1, userInfo: [NSLocalizedDescriptionKey: "No playable segments found in playlist"])
        }

        let totalCount = playlist.segments.count
        let state = HLSCoordinator(total: totalCount)

        let initFileURL = tempDirectory.appendingPathComponent("init.mp4")
        if let initURL = playlist.initSegmentURL, !fm.fileExists(atPath: initFileURL.path) {
            let data = try await fetchData(url: initURL, referer: item.referer, userAgent: item.userAgent, cookieHeader: item.cookieHeader)
            try data.write(to: initFileURL)
        }

        let keyCache = KeyCache()
        let maxWorkers = min(max(2, item.threadCount), 32)

        let speedTask = Task {
            var lastBytes: Int64 = 0
            var lastTime = Date()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                let now = Date()
                let (done, bytes) = await state.snapshot()
                let dt = now.timeIntervalSince(lastTime)
                let speed = dt > 0 ? Double(max(0, bytes - lastBytes)) / dt : 0
                lastBytes = bytes
                lastTime = now
                await onProgress(done, totalCount, bytes, speed)
            }
        }
        defer { speedTask.cancel() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var iterator = playlist.segments.makeIterator()

            func enqueueNext() {
                guard let seg = iterator.next() else { return }
                group.addTask {
                    let segFile = tempDirectory.appendingPathComponent(String(format: "seg_%06d.part", seg.index))
                    if fm.fileExists(atPath: segFile.path),
                       let attrs = try? fm.attributesOfItem(atPath: segFile.path),
                       let size = attrs[.size] as? Int64, size > 0 {
                        await state.markDone(bytes: size)
                        return
                    }

                    var data = try await self.fetchDataWithRetry(url: seg.url, referer: item.referer, userAgent: item.userAgent, cookieHeader: item.cookieHeader)
                    if let keyURL = seg.keyURL, let iv = seg.iv {
                        let keyData = try await keyCache.key(for: keyURL) {
                            try await self.fetchDataWithRetry(url: keyURL, referer: item.referer, userAgent: item.userAgent, cookieHeader: item.cookieHeader)
                        }
                        if let decrypted = self.decryptAES128(data: data, key: keyData, iv: iv) {
                            data = decrypted
                        }
                    }

                    try data.write(to: segFile)
                    await state.markDone(bytes: Int64(data.count))
                }
            }

            for _ in 0..<maxWorkers {
                enqueueNext()
            }

            while try await group.next() != nil {
                try Task.checkCancellation()
                enqueueNext()
            }
        }

        let (_, totalBytes) = await state.snapshot()
        await onProgress(totalCount, totalCount, totalBytes, 0)

        // Stage merge in hidden temp file, then move atomically into Downloads
        await onMerging(0.0)
        let mergingURL = tempDirectory.appendingPathComponent(".hls_merging.tmp")
        if fm.fileExists(atPath: mergingURL.path) {
            try? fm.removeItem(at: mergingURL)
        }
        fm.createFile(atPath: mergingURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: mergingURL)
        defer { try? outHandle.close() }

        if playlist.initSegmentURL != nil, fm.fileExists(atPath: initFileURL.path) {
            try autoreleasepool {
                let initData = try Data(contentsOf: initFileURL)
                try outHandle.write(contentsOf: initData)
            }
        }

        for idx in 0..<totalCount {
            try Task.checkCancellation()
            let segFile = tempDirectory.appendingPathComponent(String(format: "seg_%06d.part", idx))
            if fm.fileExists(atPath: segFile.path) {
                try autoreleasepool {
                    let segData = try Data(contentsOf: segFile)
                    try outHandle.write(contentsOf: segData)
                }
            }
            if idx % 20 == 0 || idx == totalCount - 1 {
                await onMerging(Double(idx + 1) / Double(totalCount))
            }
        }

        try? outHandle.synchronize()
        try? outHandle.close()

        let ext = playlist.isFMP4 ? "mp4" : "ts"
        let baseName = (item.filename as NSString).deletingPathExtension
        let finalName = baseName.isEmpty ? "video.\(ext)" : "\(baseName).\(ext)"
        let outputURL = uniqueFileURL(in: destinationDirectory, preferredName: finalName)

        try fm.moveItem(at: mergingURL, to: outputURL)
        try? fm.removeItem(at: tempDirectory)
        return outputURL
    }

    private func fetchText(url: URL, referer: String?, userAgent: String?, cookieHeader: String?) async throws -> String {
        let data = try await fetchDataWithRetry(url: url, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)
        guard let str = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
            throw URLError(.cannotDecodeRawData)
        }
        return str
    }

    private func fetchDataWithRetry(url: URL, referer: String?, userAgent: String?, cookieHeader: String?) async throws -> Data {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await fetchData(url: url, referer: referer, userAgent: userAgent, cookieHeader: cookieHeader)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                if attempt > 4 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
            }
        }
    }

    private func fetchData(url: URL, referer: String?, userAgent: String?, cookieHeader: String?) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue(
            userAgent ?? "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let cookieHeader, !cookieHeader.isEmpty {
            req.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func decryptAES128(data: Data, key: Data, iv: Data) -> Data? {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else { return nil }
        let outLength = data.count + kCCBlockSizeAES128
        var outBytes = Data(count: outLength)
        var numBytesDecrypted: size_t = 0

        let status = outBytes.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyPtr.baseAddress, kCCKeySizeAES128,
                            ivPtr.baseAddress,
                            dataPtr.baseAddress, data.count,
                            outPtr.baseAddress, outLength,
                            &numBytesDecrypted
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        outBytes.count = numBytesDecrypted
        return outBytes
    }

    private func extractIntAttribute(_ name: String, from line: String) -> Int? {
        guard let raw = extractStringAttribute(name, from: line) else { return nil }
        return Int(raw)
    }

    private func extractStringAttribute(_ name: String, from line: String) -> String? {
        let pattern = "\(name)=([^,]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
    }

    private func extractQuotedAttribute(_ name: String, from line: String) -> String? {
        let pattern = "\(name)=\"([^\"]+)\""
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range])
    }

    private func parseHexIV(_ hex: String) -> Data? {
        let clean = hex.lowercased().hasPrefix("0x") ? String(hex.dropFirst(2)) : hex
        guard clean.count == 32 else { return nil }
        var data = Data(capacity: 16)
        var idx = clean.startIndex
        for _ in 0..<16 {
            let next = clean.index(idx, offsetBy: 2)
            if let byte = UInt8(clean[idx..<next], radix: 16) {
                data.append(byte)
            } else {
                return nil
            }
            idx = next
        }
        return data
    }

    private func defaultIV(for sequence: Int) -> Data {
        var data = Data(count: 16)
        var seq = UInt64(sequence).bigEndian
        withUnsafeBytes(of: &seq) { bytes in
            data.replaceSubrange(8..<16, with: bytes)
        }
        return data
    }

    private func uniqueFileURL(in directory: URL, preferredName: String) -> URL {
        let sanitized = preferredName.replacingOccurrences(of: "/", with: "_")
        var candidate = directory.appendingPathComponent(sanitized)
        var counter = 1
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(next)
            counter += 1
        }
        return candidate
    }
}

private actor HLSCoordinator {
    private let total: Int
    private var completed = 0
    private var bytes: Int64 = 0

    init(total: Int) {
        self.total = total
    }

    func markDone(bytes: Int64) {
        self.completed += 1
        self.bytes += bytes
    }

    func snapshot() -> (Int, Int64) {
        (completed, bytes)
    }
}

private actor KeyCache {
    private var cache: [URL: Data] = [:]

    func key(for url: URL, loader: () async throws -> Data) async throws -> Data {
        if let existing = cache[url] { return existing }
        let data = try await loader()
        cache[url] = data
        return data
    }
}
