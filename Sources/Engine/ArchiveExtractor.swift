import Foundation
import Compression

enum ArchiveExtractorError: LocalizedError {
    case invalidArchive(String)
    case unsupportedCompression(UInt16)
    case zipSlipDetected(String)
    case insufficientDiskSpace(required: Int64, available: Int64)
    case crcMismatch(entry: String)
    case decompressionFailed(entry: String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail):
            return "Invalid ZIP archive: \(detail)"
        case .unsupportedCompression(let method):
            return "Unsupported ZIP compression method (\(method)). Only Stored and Deflate are supported."
        case .zipSlipDetected(let path):
            return "Blocked unsafe archive path: \(path)"
        case .insufficientDiskSpace(let required, let available):
            return "Not enough free storage. Need \(Formatters.bytes(required)), available \(Formatters.bytes(available))."
        case .crcMismatch(let entry):
            return "CRC-32 integrity check failed for \(entry)."
        case .decompressionFailed(let entry):
            return "Failed to decompress \(entry)."
        }
    }
}

struct ArchiveSummary: Equatable {
    let entryCount: Int
    let totalUncompressedBytes: Int64
    let isZip64: Bool
}

struct ArchiveEntry {
    let name: String
    let compressionMethod: UInt16
    let crc32: UInt32
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
    let isDirectory: Bool
}

/// Streaming ZIP / ZIP64 extractor using Apple's native Compression framework (~1 MB constant RAM).
enum ArchiveExtractor {
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let zip64LocatorSignature: UInt32 = 0x07064b50
    private static let zip64EocdSignature: UInt32 = 0x06064b50
    private static let centralDirSignature: UInt32 = 0x02014b50
    private static let localHeaderSignature: UInt32 = 0x04034b50
    private static let streamBufferSize = 262_144 // 256 KB

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func updateCRC32(_ crc: UInt32, bytes: UnsafeRawBufferPointer) -> UInt32 {
        var c = crc ^ 0xFFFFFFFF
        for byte in bytes {
            let idx = Int((c ^ UInt32(byte)) & 0xFF)
            c = crcTable[idx] ^ (c >> 8)
        }
        return c ^ 0xFFFFFFFF
    }

    static func crc32(of data: Data) -> UInt32 {
        data.withUnsafeBytes { ptr in
            updateCRC32(0, bytes: ptr)
        }
    }

    /// Rejects path-traversal ("Zip Slip") entries such as "../" or absolute paths.
    static func safeDestinationURL(entryName: String, inside baseDirectory: URL) throws -> URL {
        guard !entryName.isEmpty,
              !entryName.contains("\0"),
              !entryName.hasPrefix("/"),
              !entryName.hasPrefix("\\") else {
            throw ArchiveExtractorError.zipSlipDetected(entryName)
        }

        let normalized = entryName.replacingOccurrences(of: "\\", with: "/")
        let components = normalized.split(separator: "/")
        if components.contains("..") {
            throw ArchiveExtractorError.zipSlipDetected(entryName)
        }

        let baseStd = baseDirectory.standardizedFileURL
        let candidate = baseStd.appendingPathComponent(normalized).standardizedFileURL
        let basePrefix = baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/"
        guard candidate.path == baseStd.path || candidate.path.hasPrefix(basePrefix) else {
            throw ArchiveExtractorError.zipSlipDetected(entryName)
        }
        return candidate
    }

    static func inspect(archiveURL: URL) throws -> ArchiveSummary {
        let (entries, isZip64) = try parseCentralDirectory(archiveURL: archiveURL)
        let totalUncompressed = entries.reduce(Int64(0)) { acc, entry in
            acc + Int64(min(entry.uncompressedSize, UInt64(Int64.max)))
        }
        return ArchiveSummary(
            entryCount: entries.filter { !$0.isDirectory }.count,
            totalUncompressedBytes: totalUncompressed,
            isZip64: isZip64
        )
    }

    static func extract(
        archiveURL: URL,
        to destinationDirectory: URL,
        deleteArchiveAfterSuccess: Bool = false,
        onProgress: @escaping @Sendable (Double, String) async -> Void = { _, _ in }
    ) async throws -> URL {
        let fm = FileManager.default
        let (entries, _) = try parseCentralDirectory(archiveURL: archiveURL)

        let totalUncompressed = entries.reduce(Int64(0)) { acc, entry in
            acc + Int64(min(entry.uncompressedSize, UInt64(Int64.max)))
        }
        try verifyAvailableDiskSpace(requiredBytes: totalUncompressed, at: destinationDirectory)

        let stem = archiveURL.deletingPathExtension().lastPathComponent
        let targetFolder = uniqueFolderURL(in: destinationDirectory, preferredName: stem.isEmpty ? "Extracted" : stem)
        try fm.createDirectory(at: targetFolder, withIntermediateDirectories: true)

        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }

        let totalBytesDouble = Double(max(1, totalUncompressed))
        var extractedBytes: Int64 = 0

        do {
            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                let destURL = try safeDestinationURL(entryName: entry.name, inside: targetFolder)

                if entry.isDirectory {
                    try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                    continue
                }

                let parentDir = destURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

                try extractEntry(entry, from: handle, to: destURL)
                extractedBytes += Int64(min(entry.uncompressedSize, UInt64(Int64.max)))

                let progress = totalUncompressed > 0
                    ? min(1.0, Double(extractedBytes) / totalBytesDouble)
                    : Double(index + 1) / Double(max(1, entries.count))
                await onProgress(progress, entry.name)
            }
        } catch {
            try? fm.removeItem(at: targetFolder)
            throw error
        }

        if deleteArchiveAfterSuccess {
            try? fm.removeItem(at: archiveURL)
        }

        await onProgress(1.0, targetFolder.lastPathComponent)
        return targetFolder
    }

    private static func verifyAvailableDiskSpace(requiredBytes: Int64, at directory: URL) throws {
        guard requiredBytes > 0 else { return }
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? Int64(values?.volumeAvailableCapacity ?? Int.max)
        // Require at least 1.1x uncompressed size + 32 MB safety headroom
        let needed = requiredBytes + max(33_554_432, requiredBytes / 10)
        if available < needed {
            throw ArchiveExtractorError.insufficientDiskSpace(required: needed, available: available)
        }
    }

    private static func parseCentralDirectory(archiveURL: URL) throws -> ([ArchiveEntry], Bool) {
        let handle = try FileHandle(forReadingFrom: archiveURL)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 22 else {
            throw ArchiveExtractorError.invalidArchive("File is too small to be a ZIP archive.")
        }

        let tailSize = min(fileSize, UInt64(65_557))
        let tailOffset = fileSize - tailSize
        try handle.seek(toOffset: tailOffset)
        guard let tailData = try handle.read(upToCount: Int(tailSize)), tailData.count >= 22 else {
            throw ArchiveExtractorError.invalidArchive("Unable to read ZIP footer.")
        }

        var eocdPosInTail: Int?
        var cursor = tailData.count - 22
        while cursor >= 0 {
            if readUInt32(tailData, at: cursor) == eocdSignature {
                eocdPosInTail = cursor
                break
            }
            cursor -= 1
        }
        guard let eocdPos = eocdPosInTail else {
            throw ArchiveExtractorError.invalidArchive("End of Central Directory signature not found.")
        }

        var entryCount = UInt64(readUInt16(tailData, at: eocdPos + 10))
        var centralDirSize = UInt64(readUInt32(tailData, at: eocdPos + 12))
        var centralDirOffset = UInt64(readUInt32(tailData, at: eocdPos + 16))
        var isZip64 = false

        let eocdAbsoluteOffset = tailOffset + UInt64(eocdPos)
        if eocdAbsoluteOffset >= 20 {
            let locatorOffset = eocdAbsoluteOffset - 20
            try handle.seek(toOffset: locatorOffset)
            if let locator = try handle.read(upToCount: 20),
               locator.count == 20,
               readUInt32(locator, at: 0) == zip64LocatorSignature {
                let zip64EocdOffset = readUInt64(locator, at: 8)
                try handle.seek(toOffset: zip64EocdOffset)
                if let z64 = try handle.read(upToCount: 56),
                   z64.count == 56,
                   readUInt32(z64, at: 0) == zip64EocdSignature {
                    isZip64 = true
                    entryCount = readUInt64(z64, at: 32)
                    centralDirSize = readUInt64(z64, at: 40)
                    centralDirOffset = readUInt64(z64, at: 48)
                }
            }
        }

        guard centralDirOffset + centralDirSize <= fileSize else {
            throw ArchiveExtractorError.invalidArchive("Central Directory bounds exceed file size.")
        }

        try handle.seek(toOffset: centralDirOffset)
        guard let cdData = try handle.read(upToCount: Int(centralDirSize)),
              UInt64(cdData.count) == centralDirSize else {
            throw ArchiveExtractorError.invalidArchive("Failed to read Central Directory.")
        }

        var entries: [ArchiveEntry] = []
        entries.reserveCapacity(Int(min(entryCount, 100_000)))
        var offset = 0
        while offset + 46 <= cdData.count {
            guard readUInt32(cdData, at: offset) == centralDirSignature else { break }

            let method = readUInt16(cdData, at: offset + 10)
            let crc = readUInt32(cdData, at: offset + 16)
            var compSize = UInt64(readUInt32(cdData, at: offset + 20))
            var uncompSize = UInt64(readUInt32(cdData, at: offset + 24))
            let nameLen = Int(readUInt16(cdData, at: offset + 28))
            let extraLen = Int(readUInt16(cdData, at: offset + 30))
            let commentLen = Int(readUInt16(cdData, at: offset + 32))
            var localOffset = UInt64(readUInt32(cdData, at: offset + 42))

            let nameStart = offset + 46
            let extraStart = nameStart + nameLen
            let nextEntry = extraStart + extraLen + commentLen
            guard nextEntry <= cdData.count else {
                throw ArchiveExtractorError.invalidArchive("Truncated Central Directory entry.")
            }

            let nameData = cdData.subdata(in: nameStart..<extraStart)
            let name = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? "entry_\(entries.count)"

            // Parse ZIP64 extra field (header ID 0x0001) when sentinel 0xFFFFFFFF is present
            if extraLen >= 4 {
                var ex = extraStart
                let exEnd = extraStart + extraLen
                while ex + 4 <= exEnd {
                    let headerID = readUInt16(cdData, at: ex)
                    let dataSize = Int(readUInt16(cdData, at: ex + 2))
                    let fieldStart = ex + 4
                    if headerID == 0x0001, fieldStart + dataSize <= exEnd {
                        isZip64 = true
                        var p = fieldStart
                        if uncompSize == 0xFFFFFFFF, p + 8 <= fieldStart + dataSize {
                            uncompSize = readUInt64(cdData, at: p)
                            p += 8
                        }
                        if compSize == 0xFFFFFFFF, p + 8 <= fieldStart + dataSize {
                            compSize = readUInt64(cdData, at: p)
                            p += 8
                        }
                        if localOffset == 0xFFFFFFFF, p + 8 <= fieldStart + dataSize {
                            localOffset = readUInt64(cdData, at: p)
                        }
                        break
                    }
                    ex = fieldStart + dataSize
                }
            }

            let isDirectory = name.hasSuffix("/")
            entries.append(ArchiveEntry(
                name: name,
                compressionMethod: method,
                crc32: crc,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset,
                isDirectory: isDirectory
            ))
            offset = nextEntry
        }

        return (entries, isZip64)
    }

    private static func extractEntry(_ entry: ArchiveEntry, from handle: FileHandle, to destURL: URL) throws {
        try handle.seek(toOffset: entry.localHeaderOffset)
        guard let lfh = try handle.read(upToCount: 30),
              lfh.count == 30,
              readUInt32(lfh, at: 0) == localHeaderSignature else {
            throw ArchiveExtractorError.invalidArchive("Invalid local file header for \(entry.name).")
        }

        let nameLen = UInt64(readUInt16(lfh, at: 26))
        let extraLen = UInt64(readUInt16(lfh, at: 28))
        let dataOffset = entry.localHeaderOffset + 30 + nameLen + extraLen
        try handle.seek(toOffset: dataOffset)

        let fm = FileManager.default
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        fm.createFile(atPath: destURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destURL)
        defer { try? outHandle.close() }

        var runningCRC: UInt32 = 0

        switch entry.compressionMethod {
        case 0: // Stored (no compression)
            var remaining = entry.compressedSize
            while remaining > 0 {
                let toRead = Int(min(remaining, UInt64(streamBufferSize)))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw ArchiveExtractorError.invalidArchive("Unexpected EOF reading \(entry.name).")
                }
                runningCRC = chunk.withUnsafeBytes { updateCRC32(runningCRC, bytes: $0) }
                try outHandle.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }

        case 8: // Raw Deflate (Apple Compression COMPRESSION_ZLIB)
            var stream = compression_stream(
                dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
                dst_size: 0,
                src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
                src_size: 0,
                state: nil
            )
            let dummyPtr = stream.dst_ptr
            defer { dummyPtr.deallocate() }

            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw ArchiveExtractorError.decompressionFailed(entry: entry.name)
            }
            defer { compression_stream_destroy(&stream) }

            let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: streamBufferSize)
            defer { dstBuffer.deallocate() }

            var remaining = entry.compressedSize
            var finished = false

            while !finished {
                var inputChunk = Data()
                if remaining > 0 {
                    let toRead = Int(min(remaining, UInt64(streamBufferSize)))
                    if let read = try handle.read(upToCount: toRead), !read.isEmpty {
                        inputChunk = read
                        remaining -= UInt64(read.count)
                    } else {
                        remaining = 0
                    }
                }

                let flags = remaining == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

                try inputChunk.withUnsafeBytes { rawBuf in
                    let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress
                    stream.src_ptr = basePtr ?? UnsafePointer<UInt8>(bitPattern: 1)!
                    stream.src_size = rawBuf.count

                    while true {
                        stream.dst_ptr = dstBuffer
                        stream.dst_size = streamBufferSize
                        let status = compression_stream_process(&stream, flags)

                        let produced = streamBufferSize - stream.dst_size
                        if produced > 0 {
                            let outSlice = UnsafeRawBufferPointer(start: dstBuffer, count: produced)
                            runningCRC = updateCRC32(runningCRC, bytes: outSlice)
                            try outHandle.write(contentsOf: Data(bytesNoCopy: dstBuffer, count: produced, deallocator: .none))
                        }

                        if status == COMPRESSION_STATUS_END {
                            finished = true
                            break
                        } else if status == COMPRESSION_STATUS_ERROR {
                            throw ArchiveExtractorError.decompressionFailed(entry: entry.name)
                        } else if stream.src_size == 0 && produced == 0 {
                            if remaining == 0 {
                                finished = true
                            }
                            break
                        } else if stream.src_size == 0 && remaining > 0 {
                            break
                        }
                    }
                }
            }

        default:
            throw ArchiveExtractorError.unsupportedCompression(entry.compressionMethod)
        }

        if entry.crc32 != 0 && runningCRC != entry.crc32 {
            throw ArchiveExtractorError.crcMismatch(entry: entry.name)
        }
    }

    private static func uniqueFolderURL(in directory: URL, preferredName: String) -> URL {
        let sanitized = preferredName.replacingOccurrences(of: "/", with: "_")
        var candidate = directory.appendingPathComponent(sanitized, isDirectory: true)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(sanitized) (\(counter))", isDirectory: true)
            counter += 1
        }
        return candidate
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let low = UInt64(readUInt32(data, at: offset))
        let high = UInt64(readUInt32(data, at: offset + 4))
        return low | (high << 32)
    }
}
